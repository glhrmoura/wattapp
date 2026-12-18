package main

import (
	"fmt"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

const statusLifetime = 24 * time.Hour

func (b *bridge) statusName(sender types.JID, pushName string) string {
	if sender.User == b.selfUser {
		return "Você"
	}
	name := strings.TrimPrefix(b.memberName(sender, pushName), "~")
	if name == "" {
		return "+" + sender.User
	}
	return name
}

func (b *bridge) emitStatus(evt *events.Message, history bool) {
	if evt == nil || evt.Message == nil || time.Since(evt.Info.Timestamp) > statusLifetime {
		return
	}
	msg := evt.Message
	if msg.GetReactionMessage() != nil || msg.GetPollUpdateMessage() != nil {
		return
	}
	sender := b.senderOf(evt.Info)
	if p := msg.GetProtocolMessage(); p != nil {
		if p.GetType() == waE2E.ProtocolMessage_REVOKE {
			b.emit(outEvent{"type": "status_revoked", "id": p.GetKey().GetID(), "sender": sender.String()})
		}
		return
	}
	text := messageText(msg)
	if text == "" {
		return
	}
	media := mediaOf(msg)
	rawStore(evt.Info.ID, msg)
	out := b.buildInfo(evt.Info, text, history, media, msg)
	out["type"] = "status"
	out["senderName"] = b.statusName(sender, evt.Info.PushName)
	out["rawSender"] = evt.Info.Sender.ToNonAD().String()
	if ext := msg.GetExtendedTextMessage(); ext != nil && media == nil {
		if argb := ext.GetBackgroundArgb(); argb != 0 {
			out["argb"] = argb
		}
	}
	b.emit(out)
}

func (b *bridge) statusReceipt(evt *events.Receipt) {
	if evt.IsFromMe || (evt.Type != types.ReceiptTypeRead && evt.Type != types.ReceiptTypePlayed) {
		return
	}
	viewer := b.senderOf(types.MessageInfo{MessageSource: evt.MessageSource})
	b.emit(outEvent{
		"type":       "status_viewer",
		"ids":        evt.MessageIDs,
		"sender":     viewer.String(),
		"senderName": b.statusName(viewer, ""),
		"timestamp":  evt.Timestamp.Unix(),
	})
}

func (b *bridge) statusSeen(cmd command) {
	sender, err := types.ParseJID(cmd.Sender)
	if err != nil || len(cmd.IDs) == 0 {
		return
	}
	if err := b.client.MarkRead(b.ctx, cmd.IDs, time.Now(), types.StatusBroadcastJID, sender); err != nil {
		b.fail("status_seen", err)
	}
}

func (b *bridge) postTextStatus(cmd command) {
	text := strings.TrimSpace(cmd.Text)
	if text == "" {
		return
	}
	argb := cmd.Argb
	if argb == 0 {
		argb = 0xFF1F7A63
	}
	msg := &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{
		Text:           proto.String(text),
		BackgroundArgb: proto.Uint32(argb),
		TextArgb:       proto.Uint32(0xFFFFFFFF),
		Font:           waE2E.ExtendedTextMessage_SYSTEM.Enum(),
	}}
	resp, err := b.client.SendMessage(b.ctx, types.StatusBroadcastJID, msg)
	if err != nil {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
		return
	}
	rawStore(resp.ID, msg)
	b.emit(outEvent{"type": "sent", "tempId": cmd.TempID, "id": resp.ID, "chat": types.StatusBroadcastJID.String(), "timestamp": resp.Timestamp.Unix()})
}

func (b *bridge) deleteStatus(cmd command) {
	if cmd.ID == "" {
		return
	}
	if _, err := b.client.RevokeMessage(b.ctx, types.StatusBroadcastJID, cmd.ID); err != nil {
		b.fail("status_delete", err)
		return
	}
	b.emit(outEvent{"type": "status_revoked", "id": cmd.ID, "sender": b.client.Store.ID.ToNonAD().String()})
}

func channelPicture(meta *types.NewsletterMetadata) *types.ProfilePictureInfo {
	if meta.ThreadMeta.Preview.ID != "" {
		return &meta.ThreadMeta.Preview
	}
	return meta.ThreadMeta.Picture
}

func (b *bridge) announceChannel(meta *types.NewsletterMetadata, opened bool) {
	if meta == nil || meta.ID.IsEmpty() {
		return
	}
	b.names.Store(meta.ID.String(), true)
	out := outEvent{
		"type":        "channel",
		"jid":         meta.ID.String(),
		"name":        meta.ThreadMeta.Name.Text,
		"description": meta.ThreadMeta.Description.Text,
		"count":       meta.ThreadMeta.SubscriberCount,
		"verified":    meta.ThreadMeta.VerificationState == types.NewsletterVerificationStateVerified,
		"invite":      meta.ThreadMeta.InviteCode,
		"value":       opened,
	}
	if meta.ViewerMeta != nil {
		out["role"] = string(meta.ViewerMeta.Role)
		out["muted"] = meta.ViewerMeta.Mute == types.NewsletterMuteOn
	}
	b.emit(out)
	go b.channelAvatar(meta, "")
}

func (b *bridge) channelAvatar(meta *types.NewsletterMetadata, existingID string) {
	picture := channelPicture(meta)
	path := b.avatarPath(meta.ID)
	if picture == nil || (picture.URL == "" && picture.DirectPath == "") {
		return
	}
	if picture.ID != "" && picture.ID == existingID {
		if _, err := os.Stat(path); err == nil {
			return
		}
	}
	source := picture.URL
	if source == "" {
		source = "https://mmg.whatsapp.net" + picture.DirectPath
	}
	b.avatarSlot <- struct{}{}
	defer func() { <-b.avatarSlot }()
	if err := download(b.ctx, source, path); err != nil {
		return
	}
	b.emit(outEvent{"type": "avatar", "jid": meta.ID.String(), "pictureId": picture.ID, "path": path})
}

func (b *bridge) syncChannels() {
	list, err := b.client.GetSubscribedNewsletters(b.ctx)
	if err != nil {
		b.fail("channels", err)
		return
	}
	for _, meta := range list {
		b.announceChannel(meta, false)
	}
	for _, meta := range list {
		b.fetchChannelMessages(meta.ID, 0, 20)
	}
}

func (b *bridge) fetchChannelMessages(jid types.JID, before types.MessageServerID, count int) {
	defer b.emit(outEvent{"type": "channel_loaded", "chat": jid.String()})
	list, err := b.client.GetNewsletterMessages(b.ctx, jid, &whatsmeow.GetNewsletterMessagesParams{Count: count, Before: before})
	if err != nil {
		b.fail("channel_messages", err)
		return
	}
	for _, item := range list {
		if item.Message == nil {
			continue
		}
		info := types.MessageInfo{
			MessageSource: types.MessageSource{Chat: jid, Sender: jid},
			ID:            item.MessageID,
			ServerID:      item.MessageServerID,
			Timestamp:     item.Timestamp,
		}
		b.emitChannel(info, item.Message, true, item)
	}
}

func (b *bridge) emitChannelMessage(evt *events.Message, history bool) {
	msg := evt.Message
	if msg == nil || msg.GetReactionMessage() != nil || msg.GetPollUpdateMessage() != nil {
		return
	}
	chat := evt.Info.Chat.ToNonAD()
	if p := msg.GetProtocolMessage(); p != nil {
		if p.GetType() == waE2E.ProtocolMessage_REVOKE {
			b.emit(outEvent{"type": "revoked", "chat": chat.String(), "id": p.GetKey().GetID(), "fromMe": false})
		}
		return
	}
	if evt.NewsletterMeta != nil && !evt.NewsletterMeta.EditTS.IsZero() {
		if text := messageText(msg); text != "" {
			b.emit(outEvent{"type": "edited", "chat": chat.String(), "id": evt.Info.ID, "text": text, "caption": captionOf(msg)})
		}
		return
	}
	b.emitChannel(evt.Info, msg, history, nil)
}

func (b *bridge) emitChannel(info types.MessageInfo, msg *waE2E.Message, history bool, item *types.NewsletterMessage) {
	text := messageText(msg)
	if text == "" {
		return
	}
	if info.ID == "" {
		info.ID = strconv.Itoa(info.ServerID)
	}
	info.IsFromMe = false
	info.PushName = ""
	media := mediaOf(msg)
	rawStore(info.ID, msg)
	out := b.buildInfo(info, text, history, media, msg)
	out["senderName"] = ""
	out["serverId"] = info.ServerID
	if item != nil {
		out["reactionCounts"] = item.ReactionCounts
		out["views"] = item.ViewsCount
	}
	b.emit(out)
}

func (b *bridge) emitChannelCounts(jid types.JID, list []*types.NewsletterMessage) {
	items := []map[string]any{}
	for _, item := range list {
		if item == nil || item.MessageServerID == 0 {
			continue
		}
		items = append(items, map[string]any{"serverId": item.MessageServerID, "reactionCounts": item.ReactionCounts, "views": item.ViewsCount})
	}
	if len(items) > 0 {
		b.emit(outEvent{"type": "channel_counts", "chat": jid.String(), "items": items})
	}
}

func channelJID(raw string) (types.JID, error) {
	jid, err := types.ParseJID(raw)
	if err != nil {
		return jid, err
	}
	if jid.Server != types.NewsletterServer {
		return jid, fmt.Errorf("não é um canal: %s", raw)
	}
	return jid, nil
}

func channelCode(raw string) string {
	text := strings.TrimSpace(raw)
	if parsed, err := url.Parse(text); err == nil && parsed.Host != "" {
		text = parsed.Path
	}
	if i := strings.Index(text, "channel/"); i >= 0 {
		text = text[i+len("channel/"):]
	}
	return strings.Trim(strings.SplitN(text, "/", 2)[0], " /")
}

func (b *bridge) followChannel(cmd command) {
	code := channelCode(cmd.Text)
	if code == "" {
		b.emit(outEvent{"type": "channel_failed", "message": "Cole o link de um canal do WhatsApp."})
		return
	}
	meta, err := b.client.GetNewsletterInfoWithInvite(b.ctx, code)
	if err != nil || meta == nil {
		b.emit(outEvent{"type": "channel_failed", "message": "Não foi possível encontrar este canal. Confira o link."})
		return
	}
	if meta.ViewerMeta == nil || meta.ViewerMeta.Role == "" || meta.ViewerMeta.Role == types.NewsletterRoleGuest {
		if err := b.client.FollowNewsletter(b.ctx, meta.ID); err != nil {
			b.emit(outEvent{"type": "channel_failed", "message": "Não foi possível seguir o canal. Tente de novo."})
			return
		}
		meta.ViewerMeta = &types.NewsletterViewerMetadata{Role: types.NewsletterRoleSubscriber, Mute: types.NewsletterMuteOn}
	}
	b.announceChannel(meta, true)
	b.fetchChannelMessages(meta.ID, 0, 30)
}

func (b *bridge) unfollowChannel(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil {
		return
	}
	if err := b.client.UnfollowNewsletter(b.ctx, jid); err != nil {
		b.emit(outEvent{"type": "channel_failed", "message": "Não foi possível deixar de seguir o canal. Tente de novo."})
		return
	}
	b.emit(outEvent{"type": "deleted", "jid": jid.String()})
}

func (b *bridge) muteChannel(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil {
		return
	}
	if err := b.client.NewsletterToggleMute(b.ctx, jid, cmd.Value); err != nil {
		b.emit(outEvent{"type": "settings", "jid": jid.String(), "muted": !cmd.Value})
		b.fail("channel_mute", err)
		return
	}
	b.emit(outEvent{"type": "settings", "jid": jid.String(), "muted": cmd.Value})
}

func (b *bridge) reactChannel(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil || cmd.ServerID == 0 {
		return
	}
	if err := b.client.NewsletterSendReaction(b.ctx, jid, cmd.ServerID, cmd.Text, ""); err != nil {
		b.fail("channel_react", err)
	}
}

func (b *bridge) openChannel(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil {
		return
	}
	b.client.NewsletterSubscribeLiveUpdates(b.ctx, jid)
	b.fetchChannelMessages(jid, 0, 30)
	if updates, err := b.client.GetNewsletterMessageUpdates(b.ctx, jid, &whatsmeow.GetNewsletterUpdatesParams{Count: 100}); err == nil {
		b.emitChannelCounts(jid, updates)
	}
}

func (b *bridge) channelViewed(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil || len(cmd.ServerIDs) == 0 {
		return
	}
	if err := b.client.NewsletterMarkViewed(b.ctx, jid, cmd.ServerIDs); err != nil {
		b.fail("channel_viewed", err)
	}
}

func (b *bridge) olderChannelMessages(cmd command) {
	jid, err := channelJID(cmd.Chat)
	if err != nil || cmd.ServerID == 0 {
		return
	}
	b.fetchChannelMessages(jid, cmd.ServerID, 30)
}
