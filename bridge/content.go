package main

import (
	"encoding/hex"
	"time"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

func pollOf(m *waE2E.Message) *waE2E.PollCreationMessage {
	if m == nil {
		return nil
	}
	for _, poll := range []*waE2E.PollCreationMessage{
		m.GetPollCreationMessage(), m.GetPollCreationMessageV2(), m.GetPollCreationMessageV3(),
		m.GetPollCreationMessageV5(), m.GetPollCreationMessageV6(),
	} {
		if poll != nil {
			return poll
		}
	}
	switch {
	case m.GetPollCreationMessageV4() != nil:
		return pollOf(m.GetPollCreationMessageV4().GetMessage())
	case m.GetEphemeralMessage() != nil:
		return pollOf(m.GetEphemeralMessage().GetMessage())
	}
	return nil
}

func unwrap(m *waE2E.Message) *waE2E.Message {
	if m.GetEphemeralMessage() != nil {
		return unwrap(m.GetEphemeralMessage().GetMessage())
	}
	return m
}

func (b *bridge) addContent(out outEvent, info types.MessageInfo, msg *waE2E.Message) {
	if poll := pollOf(msg); poll != nil {
		options := []string{}
		for _, option := range poll.GetOptions() {
			options = append(options, option.GetOptionName())
		}
		out["poll"] = map[string]any{
			"name":       poll.GetName(),
			"options":    options,
			"selectable": poll.GetSelectableOptionsCount(),
			"rawSender":  info.Sender.ToNonAD().String(),
			"rawChat":    info.Chat.String(),
		}
	}
	inner := unwrap(msg)
	if loc := inner.GetLocationMessage(); loc != nil {
		out["location"] = map[string]any{"lat": loc.GetDegreesLatitude(), "lng": loc.GetDegreesLongitude(), "name": loc.GetName(), "address": loc.GetAddress(), "live": false}
	} else if live := inner.GetLiveLocationMessage(); live != nil {
		out["location"] = map[string]any{"lat": live.GetDegreesLatitude(), "lng": live.GetDegreesLongitude(), "name": live.GetCaption(), "address": "", "live": true}
	}
	if contact := inner.GetContactMessage(); contact != nil {
		out["vcards"] = []map[string]string{{"name": contact.GetDisplayName(), "vcard": contact.GetVcard()}}
	} else if array := inner.GetContactsArrayMessage(); array != nil {
		list := []map[string]string{}
		for _, contact := range array.GetContacts() {
			list = append(list, map[string]string{"name": contact.GetDisplayName(), "vcard": contact.GetVcard()})
		}
		out["vcards"] = list
	}
	if contextOf(msg).GetIsForwarded() {
		out["forwarded"] = true
	}
	if expiration := contextOf(msg).GetExpiration(); expiration > 0 {
		out["expiration"] = expiration
	}
}

func (b *bridge) emitPollVote(evt *events.Message) {
	update := evt.Message.GetPollUpdateMessage()
	vote, err := b.client.DecryptPollVote(b.ctx, evt)
	if err != nil || update == nil {
		return
	}
	hashes := []string{}
	for _, option := range vote.GetSelectedOptions() {
		hashes = append(hashes, hex.EncodeToString(option))
	}
	voter := b.senderOf(evt.Info).String()
	if evt.Info.IsFromMe {
		voter = "me"
	}
	b.emit(outEvent{
		"type":   "poll_vote",
		"chat":   b.chatOf(evt.Info).String(),
		"id":     update.GetPollCreationMessageKey().GetID(),
		"sender": voter,
		"ids":    hashes,
	})
}

func (b *bridge) sendBuilt(cmd command, jid types.JID, msg *waE2E.Message, extra outEvent) {
	resp, err := b.client.SendMessage(b.ctx, jid, msg)
	if err != nil {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
		return
	}
	rawStore(resp.ID, msg)
	out := outEvent{"type": "sent", "tempId": cmd.TempID, "id": resp.ID, "chat": cmd.Chat, "timestamp": resp.Timestamp.Unix()}
	for k, v := range extra {
		out[k] = v
	}
	b.emit(out)
}

func expirationContext(cmd command) *waE2E.ContextInfo {
	if cmd.Expiration == 0 {
		return nil
	}
	return &waE2E.ContextInfo{Expiration: proto.Uint32(cmd.Expiration)}
}

func (b *bridge) createPoll(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil || cmd.Text == "" || len(cmd.IDs) < 2 {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": "Enquete inválida"})
		return
	}
	selectable := 1
	if cmd.Value {
		selectable = 0
	}
	msg := b.client.BuildPollCreation(cmd.Text, cmd.IDs, selectable)
	if ctx := expirationContext(cmd); ctx != nil {
		msg.PollCreationMessage.ContextInfo = ctx
	}
	own := ""
	if id := b.client.Store.ID; id != nil {
		own = id.ToNonAD().String()
		if jid.Server == types.GroupServer && b.client.Store.LID.User != "" {
			if info, err := b.client.GetGroupInfo(b.ctx, jid); err == nil && info.AddressingMode == types.AddressingModeLID {
				own = b.client.Store.LID.ToNonAD().String()
			}
		}
	}
	b.sendBuilt(cmd, jid, msg, outEvent{"rawSender": own, "rawChat": jid.String()})
}

func (b *bridge) votePoll(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	rawChat, err := types.ParseJID(cmd.Text)
	if err != nil {
		rawChat = chat
	}
	sender, err := types.ParseJID(cmd.Sender)
	if err != nil {
		return
	}
	info := &types.MessageInfo{
		MessageSource: types.MessageSource{Chat: rawChat, Sender: sender, IsFromMe: cmd.FromMe, IsGroup: rawChat.Server == types.GroupServer},
		ID:            cmd.ID,
	}
	msg, err := b.client.BuildPollVote(b.ctx, info, cmd.IDs)
	if err != nil {
		b.fail("poll", err)
		return
	}
	if _, err := b.client.SendMessage(b.ctx, rawChat, msg); err != nil {
		b.fail("poll", err)
	}
}

func (b *bridge) sendContact(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	msg := &waE2E.Message{ContactMessage: &waE2E.ContactMessage{
		DisplayName: proto.String(cmd.Text), Vcard: proto.String(cmd.VCard), ContextInfo: expirationContext(cmd),
	}}
	b.sendBuilt(cmd, jid, msg, nil)
}

func (b *bridge) sendLocation(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	msg := &waE2E.Message{LocationMessage: &waE2E.LocationMessage{
		DegreesLatitude: proto.Float64(cmd.Lat), DegreesLongitude: proto.Float64(cmd.Lng),
		Name: optional(cmd.Text), ContextInfo: expirationContext(cmd),
	}}
	b.sendBuilt(cmd, jid, msg, nil)
}

func (b *bridge) setEphemeral(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	if err := b.client.SetDisappearingTimer(b.ctx, jid, time.Duration(cmd.Seconds)*time.Second, time.Now()); err != nil {
		b.fail("ephemeral", err)
		return
	}
	b.emit(outEvent{"type": "ephemeral", "chat": b.canonical(jid).String(), "seconds": cmd.Seconds})
}

func (b *bridge) addSystemContent(out outEvent, info types.MessageInfo, msg *waE2E.Message) {
	inner := unwrap(msg)
	actor := "Você"
	if !info.IsFromMe {
		actor = b.actorName(b.senderOf(info))
	}
	if pin := inner.GetPinInChatMessage(); pin != nil {
		pinned := pin.GetType() != waE2E.PinInChatMessage_UNPIN_FOR_ALL
		out["system"] = true
		out["pinTarget"] = pin.GetKey().GetID()
		out["pinned"] = pinned
		if pinned {
			out["text"] = actor + " fixou uma mensagem"
		} else {
			out["text"] = actor + " desafixou uma mensagem"
		}
	}
	if p := inner.GetProtocolMessage(); p != nil && p.GetType() == waE2E.ProtocolMessage_EPHEMERAL_SETTING {
		out["system"] = true
	}
}

func (b *bridge) pinMessage(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	pinType := waE2E.PinInChatMessage_PIN_FOR_ALL
	if !cmd.Value {
		pinType = waE2E.PinInChatMessage_UNPIN_FOR_ALL
	}
	key := &waCommon.MessageKey{RemoteJID: proto.String(chat.String()), FromMe: proto.Bool(cmd.FromMe), ID: proto.String(cmd.ID)}
	if chat.Server == types.GroupServer && !cmd.FromMe && cmd.Sender != "" {
		key.Participant = proto.String(cmd.Sender)
	}
	duration := cmd.Seconds
	if duration == 0 {
		duration = 604800
	}
	msg := &waE2E.Message{
		PinInChatMessage: &waE2E.PinInChatMessage{Key: key, Type: pinType.Enum(), SenderTimestampMS: proto.Int64(time.Now().UnixMilli())},
		MessageContextInfo: &waE2E.MessageContextInfo{
			MessageAddOnDurationInSecs: proto.Uint32(duration),
		},
	}
	if _, err := b.client.SendMessage(b.ctx, chat, msg); err != nil {
		b.fail("pin_msg", err)
	}
}

func (b *bridge) starMessage(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	sender := types.EmptyJID
	if !cmd.FromMe && chat.Server == types.GroupServer {
		if parsed, err := types.ParseJID(cmd.Sender); err == nil {
			sender = parsed
		}
	}
	if err := b.client.SendAppState(b.ctx, appstate.BuildStar(chat, sender, cmd.ID, cmd.FromMe, cmd.Value)); err != nil {
		b.fail("star", err)
	}
}

func (b *bridge) handleStar(evt *events.Star) {
	chat := b.canonical(evt.ChatJID)
	if ignored(chat) || evt.Action == nil {
		return
	}
	b.emit(outEvent{"type": "star", "chat": chat.String(), "id": evt.MessageID, "value": evt.Action.GetStarred()})
}

func (b *bridge) receiptDetail(evt *events.Receipt, status string) {
	reader := b.canonical(evt.Sender)
	if evt.IsGroup {
		reader = b.canonical(evt.Sender.ToNonAD())
	}
	b.emit(outEvent{
		"type":      "receipt_detail",
		"chat":      b.canonical(evt.Chat).String(),
		"ids":       evt.MessageIDs,
		"sender":    reader.ToNonAD().String(),
		"status":    status,
		"timestamp": evt.Timestamp.Unix(),
	})
}

func (b *bridge) requestHistory(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil || cmd.ID == "" {
		return
	}
	info := &types.MessageInfo{
		MessageSource: types.MessageSource{Chat: chat, IsFromMe: cmd.FromMe, IsGroup: chat.Server == types.GroupServer},
		ID:            cmd.ID,
		Timestamp:     time.Unix(int64(cmd.Seconds), 0),
	}
	if _, err := b.client.SendPeerMessage(b.ctx, b.client.BuildHistorySyncRequest(info, 50)); err != nil {
		b.fail("history", err)
	}
}
