package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/gif"
	_ "image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	_ "github.com/mattn/go-sqlite3"
	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCompanionReg"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waMmsRetry"
	"go.mau.fi/whatsmeow/proto/waWeb"
	"go.mau.fi/whatsmeow/store"
	"go.mau.fi/whatsmeow/store/sqlstore"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	waLog "go.mau.fi/whatsmeow/util/log"
	xwebp "golang.org/x/image/webp"
	"google.golang.org/protobuf/proto"
)

type outEvent map[string]any

type command struct {
	Cmd          string   `json:"cmd"`
	Chat         string   `json:"chat"`
	Text         string   `json:"text"`
	TempID       string   `json:"tempId"`
	IDs          []string `json:"ids"`
	Sender       string   `json:"sender"`
	PictureID    string   `json:"pictureId"`
	Value        bool     `json:"value"`
	Duration     int64    `json:"duration"`
	ID           string   `json:"id"`
	Timestamp    int64    `json:"timestamp"`
	FromMe       bool     `json:"fromMe"`
	Path         string   `json:"path"`
	Kind         string   `json:"kind"`
	FileName     string   `json:"fileName"`
	Mime         string   `json:"mime"`
	Thumb        []byte   `json:"thumb"`
	Width        uint32   `json:"width"`
	Height       uint32   `json:"height"`
	Seconds      uint32   `json:"seconds"`
	Waveform     []byte   `json:"waveform"`
	QuotedID     string   `json:"quotedId"`
	QuotedChat   string   `json:"quotedChat"`
	QuotedMedia  string   `json:"quotedMedia"`
	QuotedThumb  []byte   `json:"quotedThumb"`
	Forwarded    bool     `json:"forwarded"`
	QuotedSender string   `json:"quotedSender"`
	QuotedText   string   `json:"quotedText"`
	QuotedFromMe bool     `json:"quotedFromMe"`
	Mentions     []string `json:"mentions"`
	VCard        string   `json:"vcard"`
	Lat          float64  `json:"lat"`
	Lng          float64  `json:"lng"`
	Expiration   uint32   `json:"expiration"`
	Argb         uint32   `json:"argb"`
	ServerID     int      `json:"serverId"`
	ServerIDs    []int    `json:"serverIds"`
}

type bridge struct {
	client       *whatsmeow.Client
	names        sync.Map
	reconnecting sync.Mutex
	ctx          context.Context
	selfUser     string
	avatarDir    string
	avatarSlot   chan struct{}
	mediaDir     string
	mediaSlot    chan struct{}
	db           *sql.DB
	blockMu      sync.Mutex
	blockHash    string
	sink         func(outEvent)
	retries      sync.Map
	groupSizes   sync.Map
	tallyMu      sync.Mutex
	tally        map[string]*receiptTally
	tallyOrder   []string
}

func (b *bridge) emitSetting(raw types.JID, key string, value bool) {
	jid := b.canonical(raw)
	if ignored(jid) {
		return
	}
	if value {
		b.resolveName(jid, "")
	}
	b.emit(outEvent{"type": "settings", "jid": jid.String(), key: value})
}

func (b *bridge) deleteChat(cmd command) {
	if err := b.deleteChatErr(cmd); err != nil {
		b.fail("delete", err)
	}
}

func (b *bridge) resyncLocks() {
	flag := filepath.Join(filepath.Dir(b.avatarDir), "lock-sync-v1")
	if _, err := os.Stat(flag); err == nil {
		return
	}
	for _, name := range appstate.AllPatchNames {
		if err := b.client.FetchAppState(b.ctx, name, true, false); err != nil {
			return
		}
	}
	if err := os.WriteFile(flag, []byte("ok"), 0o644); err != nil {
		b.fail("storage", err)
	}
}

func (b *bridge) emitBlocklist(list *types.Blocklist) {
	if list == nil {
		return
	}
	b.blockMu.Lock()
	b.blockHash = list.DHash
	b.blockMu.Unlock()
	ids := []string{}
	for _, item := range list.Items {
		if !item.PN.IsEmpty() {
			ids = append(ids, item.PN.ToNonAD().String())
		}
		if !item.LID.IsEmpty() {
			ids = append(ids, b.canonical(item.LID).String(), item.LID.ToNonAD().String())
		}
	}
	b.emit(outEvent{"type": "blocklist", "ids": ids})
}

func (b *bridge) refreshBlocklist() {
	list, err := b.client.GetBlocklist(b.ctx, "")
	if err == nil {
		b.emitBlocklist(list)
	}
}

func (b *bridge) block(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil || jid.Server == types.GroupServer {
		return
	}
	action := events.BlocklistChangeActionUnblock
	if cmd.Value {
		action = events.BlocklistChangeActionBlock
	}
	b.blockMu.Lock()
	hash := b.blockHash
	b.blockMu.Unlock()
	list, err := b.client.UpdateBlocklist(b.ctx, jid, action, hash)
	if err != nil {
		b.fail("block", err)
		b.refreshBlocklist()
		return
	}
	b.emitBlocklist(list)
}

func (b *bridge) altJID(jid types.JID) types.JID {
	if jid.Server == types.DefaultUserServer {
		if lid, err := b.client.Store.LIDs.GetLIDForPN(b.ctx, jid); err == nil && !lid.IsEmpty() {
			return lid.ToNonAD()
		}
	}
	return jid
}

func isMuted(until time.Time) bool {
	return !until.IsZero() && (until.Unix() < 0 || until.After(time.Now()))
}

func (b *bridge) emitSettings(jid types.JID) {
	archived, pinned, muted, found := false, false, false, false
	for _, candidate := range []types.JID{jid, b.altJID(jid)} {
		settings, err := b.client.Store.ChatSettings.GetChatSettings(b.ctx, candidate)
		if err != nil || !settings.Found {
			continue
		}
		found = true
		archived = archived || settings.Archived
		pinned = pinned || settings.Pinned
		muted = muted || isMuted(settings.MutedUntil)
	}
	if !found {
		return
	}
	b.emit(outEvent{"type": "settings", "jid": jid.String(), "archived": archived, "pinned": pinned, "muted": muted})
}

func (b *bridge) syncAllSettings() {
	if b.db == nil {
		return
	}
	rows, err := b.db.QueryContext(b.ctx, "SELECT DISTINCT chat_jid FROM whatsmeow_chat_settings WHERE archived OR pinned OR muted_until <> 0")
	if err != nil {
		return
	}
	var jids []string
	for rows.Next() {
		var raw string
		if rows.Scan(&raw) == nil {
			jids = append(jids, raw)
		}
	}
	rows.Close()
	for _, raw := range jids {
		parsed, err := types.ParseJID(raw)
		if err != nil {
			continue
		}
		jid := b.canonical(parsed)
		if ignored(jid) {
			continue
		}
		b.resolveName(jid, "")
		b.emitSettings(jid)
	}
}

func (b *bridge) changeSetting(cmd command) {
	if err := b.changeSettingErr(cmd); err != nil {
		b.fail(cmd.Cmd, err)
		if parsed, perr := types.ParseJID(cmd.Chat); perr == nil {
			b.emitSettings(b.canonical(parsed))
		}
	}
}

type mediaInfo struct {
	kind     string
	caption  string
	thumb    []byte
	download whatsmeow.DownloadableMessage
	ext      string
	fileName string
	size     uint64
	seconds  uint32
	waveform []byte
	ptt      bool
}

func mediaOf(m *waE2E.Message) *mediaInfo {
	if m == nil {
		return nil
	}
	switch {
	case m.GetImageMessage() != nil:
		img := m.GetImageMessage()
		return &mediaInfo{kind: "image", caption: img.GetCaption(), thumb: img.GetJPEGThumbnail(), download: img, ext: ".jpg"}
	case m.GetStickerMessage() != nil:
		return &mediaInfo{kind: "sticker", download: m.GetStickerMessage(), ext: ".webp"}
	case m.GetDocumentMessage() != nil:
		doc := m.GetDocumentMessage()
		ext := filepath.Ext(doc.GetFileName())
		if ext == "" {
			ext = ".bin"
		}
		return &mediaInfo{kind: "document", caption: doc.GetCaption(), download: doc, ext: ext, fileName: doc.GetFileName(), size: doc.GetFileLength()}
	case m.GetAudioMessage() != nil:
		audio := m.GetAudioMessage()
		ext := ".ogg"
		if mime := audio.GetMimetype(); mime != "" && !strings.Contains(mime, "ogg") {
			ext = map[string]string{"audio/mp4": ".m4a", "audio/mpeg": ".mp3", "audio/aac": ".aac", "audio/amr": ".amr"}[strings.Split(mime, ";")[0]]
			if ext == "" {
				ext = ".m4a"
			}
		}
		return &mediaInfo{kind: "audio", download: audio, ext: ext, size: audio.GetFileLength(), seconds: audio.GetSeconds(), waveform: audio.GetWaveform(), ptt: audio.GetPTT()}
	case m.GetVideoMessage() != nil:
		return videoMedia(m.GetVideoMessage())
	case m.GetPtvMessage() != nil:
		return videoMedia(m.GetPtvMessage())
	case m.GetDocumentWithCaptionMessage() != nil:
		return mediaOf(m.GetDocumentWithCaptionMessage().GetMessage())
	case m.GetEphemeralMessage() != nil:
		return mediaOf(m.GetEphemeralMessage().GetMessage())
	case m.GetViewOnceMessage() != nil:
		return mediaOf(m.GetViewOnceMessage().GetMessage())
	}
	return nil
}

func videoMedia(v *waE2E.VideoMessage) *mediaInfo {
	return &mediaInfo{kind: "video", caption: v.GetCaption(), thumb: v.GetJPEGThumbnail(), download: v, ext: ".mp4", size: v.GetFileLength(), seconds: v.GetSeconds()}
}

type mediaRef struct {
	Chat       string `json:"c"`
	RawChat    string `json:"rc"`
	Sender     string `json:"s"`
	FromMe     bool   `json:"fm"`
	IsGroup    bool   `json:"g"`
	ID         string `json:"id"`
	Path       string `json:"p"`
	DirectPath string `json:"dp"`
	MediaKey   []byte `json:"k"`
	EncSHA     []byte `json:"e"`
	SHA        []byte `json:"h"`
	Type       string `json:"t"`
}

func (b *bridge) refFor(info types.MessageInfo, chat types.JID, path string, msg whatsmeow.DownloadableMessage) mediaRef {
	return mediaRef{
		Chat:       chat.String(),
		RawChat:    info.Chat.String(),
		Sender:     info.Sender.String(),
		FromMe:     info.IsFromMe,
		IsGroup:    info.IsGroup,
		ID:         info.ID,
		Path:       path,
		DirectPath: msg.GetDirectPath(),
		MediaKey:   msg.GetMediaKey(),
		EncSHA:     msg.GetFileEncSHA256(),
		SHA:        msg.GetFileSHA256(),
		Type:       string(whatsmeow.GetMediaType(msg)),
	}
}

func encodeRef(ref mediaRef) string {
	data, err := json.Marshal(ref)
	if err != nil {
		return ""
	}
	return base64.StdEncoding.EncodeToString(data)
}

func decodeRef(token string) (mediaRef, error) {
	var ref mediaRef
	data, err := base64.StdEncoding.DecodeString(token)
	if err != nil {
		return ref, err
	}
	err = json.Unmarshal(data, &ref)
	return ref, err
}

func safeName(parts ...string) string {
	name := strings.Join(parts, "_")
	return strings.Map(func(r rune) rune {
		if r == '/' || r == ':' || r == '\\' {
			return '-'
		}
		return r
	}, name)
}

func writeFile(path string, data []byte) error {
	tmp, err := os.CreateTemp(filepath.Dir(path), ".media-*")
	if err != nil {
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmp.Name())
		return err
	}
	tmp.Close()
	return os.Rename(tmp.Name(), path)
}

func (b *bridge) prepareMedia(info types.MessageInfo, chat types.JID, media *mediaInfo, history bool) (string, string) {
	base := filepath.Join(b.mediaDir, safeName(chat.String(), info.ID))
	full := base + media.ext
	token := ""
	if media.download != nil {
		token = encodeRef(b.refFor(info, chat, full, media.download))
	}
	if _, err := os.Stat(full); err == nil {
		return full, token
	}
	auto := media.download != nil
	switch media.kind {
	case "document":
		auto = auto && !history && media.size <= 25*1024*1024
	case "audio":
		auto = auto && media.size <= 16*1024*1024
	case "video":
		auto = auto && !history && media.size <= 16*1024*1024
	}
	if auto {
		go b.downloadRef(b.refFor(info, chat, full, media.download), true)
	}
	if len(media.thumb) > 0 {
		thumb := base + "-thumb.jpg"
		if writeFile(thumb, media.thumb) == nil {
			return thumb, token
		}
	}
	return "", token
}

func (b *bridge) downloadToken(token string) {
	ref, err := decodeRef(token)
	if err != nil || ref.ID == "" || ref.Path == "" || !strings.HasPrefix(filepath.Clean(ref.Path), b.mediaDir) {
		b.emit(outEvent{"type": "media_failed", "message": "Não foi possível baixar a mídia"})
		return
	}
	if _, err := os.Stat(ref.Path); err == nil {
		b.emit(outEvent{"type": "media", "chat": ref.Chat, "id": ref.ID, "path": ref.Path})
		return
	}
	b.downloadRef(ref, true)
}

func expiredMedia(err error) bool {
	return errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith403) ||
		errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith404) ||
		errors.Is(err, whatsmeow.ErrMediaDownloadFailedWith410) ||
		errors.Is(err, whatsmeow.ErrNoURLPresent)
}

func (b *bridge) downloadRef(ref mediaRef, allowRetry bool) {
	b.mediaSlot <- struct{}{}
	ctx, cancel := context.WithTimeout(b.ctx, 5*time.Minute)
	key := ref.MediaKey
	if ref.EncSHA == nil {
		key = nil
	}
	var data []byte
	err := whatsmeow.ErrNoURLPresent
	if strings.HasPrefix(ref.DirectPath, "/") {
		data, err = b.client.DownloadMediaWithPath(ctx, ref.DirectPath, ref.EncSHA, ref.SHA, key, whatsmeow.MediaType(ref.Type), "", false)
	}
	if err == nil {
		err = writeFile(ref.Path, data)
	}
	cancel()
	<-b.mediaSlot
	if err == nil {
		b.emit(outEvent{"type": "media", "chat": ref.Chat, "id": ref.ID, "path": ref.Path})
		return
	}
	if allowRetry && expiredMedia(err) && len(ref.MediaKey) > 0 && b.requestMediaRetry(ref) == nil {
		return
	}
	b.mediaFailed(ref, "Não foi possível baixar a mídia. Abra a conversa no celular e tente de novo.")
}

func (b *bridge) mediaFailed(ref mediaRef, message string) {
	b.emit(outEvent{"type": "media_failed", "chat": ref.Chat, "id": ref.ID, "message": message})
}

func (b *bridge) requestMediaRetry(ref mediaRef) error {
	chat, err := types.ParseJID(ref.RawChat)
	if err != nil {
		return err
	}
	sender, _ := types.ParseJID(ref.Sender)
	info := &types.MessageInfo{
		MessageSource: types.MessageSource{Chat: chat, Sender: sender, IsFromMe: ref.FromMe, IsGroup: ref.IsGroup},
		ID:            ref.ID,
	}
	b.retries.Store(ref.ID, ref)
	if err := b.client.SendMediaRetryReceipt(b.ctx, info, ref.MediaKey); err != nil {
		b.retries.Delete(ref.ID)
		return err
	}
	go func() {
		time.Sleep(90 * time.Second)
		if _, pending := b.retries.LoadAndDelete(ref.ID); pending {
			b.mediaFailed(ref, "O celular não reenviou a mídia. Abra a conversa no celular e tente de novo.")
		}
	}()
	return nil
}

func (b *bridge) handleMediaRetry(evt *events.MediaRetry) {
	value, ok := b.retries.LoadAndDelete(evt.MessageID)
	if !ok {
		return
	}
	ref := value.(mediaRef)
	notif, err := whatsmeow.DecryptMediaRetryNotification(evt, ref.MediaKey)
	if err != nil || notif.GetResult() != waMmsRetry.MediaRetryNotification_SUCCESS || notif.GetDirectPath() == "" {
		b.mediaFailed(ref, "A mídia não está mais disponível no celular.")
		return
	}
	ref.DirectPath = notif.GetDirectPath()
	b.downloadRef(ref, false)
}

func (b *bridge) emit(e outEvent) {
	if b.sink != nil {
		b.sink(e)
	}
}

func (b *bridge) fail(context string, err error) {
	b.emit(outEvent{"type": "error", "message": fmt.Sprintf("%s: %v", context, err)})
}

func (b *bridge) canonical(jid types.JID) types.JID {
	jid = jid.ToNonAD()
	if jid.Server == types.HiddenUserServer {
		if pn, err := b.client.Store.LIDs.GetPNForLID(b.ctx, jid); err == nil && !pn.IsEmpty() {
			return pn.ToNonAD()
		}
	}
	return jid
}

func ignored(jid types.JID) bool {
	return jid.Server == types.BroadcastServer || jid.Server == types.NewsletterServer || jid.IsEmpty()
}

func (b *bridge) contactName(jid types.JID) string {
	info, err := b.client.Store.Contacts.GetContact(b.ctx, jid)
	if err == nil && info.Found {
		for _, n := range []string{info.FullName, info.FirstName, info.PushName, info.BusinessName} {
			if n != "" {
				return n
			}
		}
	}
	if jid.Server == types.DefaultUserServer {
		return "+" + jid.User
	}
	return jid.User
}

func (b *bridge) resolveName(jid types.JID, hint string) {
	named, done := b.names.LoadOrStore(jid.String(), hint != "")
	if done && (named.(bool) || hint == "") {
		return
	}
	b.names.Store(jid.String(), hint != "")
	go b.emitName(jid, hint)
}

func (b *bridge) emitName(jid types.JID, hint string) {
	if jid.Server == types.NewsletterServer {
		if meta, err := b.client.GetNewsletterInfo(b.ctx, jid); err == nil {
			b.announceChannel(meta, false)
		}
		return
	}
	isGroup := jid.Server == types.GroupServer
	name := ""
	if isGroup {
		if info, err := b.client.GetGroupInfo(b.ctx, jid); err == nil {
			name = info.Name
		}
	} else if contact := b.contactName(jid); contact != "+"+jid.User && contact != jid.User {
		name = contact
	}
	if name == "" {
		name = hint
	}
	fallback := name == ""
	if fallback {
		name = b.contactName(jid)
	}
	b.emit(outEvent{"type": "chat", "jid": jid.String(), "name": name, "isGroup": isGroup, "fallback": fallback})
}

func (b *bridge) memberName(jid types.JID, pushName string) string {
	info, err := b.client.Store.Contacts.GetContact(b.ctx, jid)
	if err == nil && info.Found {
		for _, n := range []string{info.FullName, info.FirstName} {
			if n != "" {
				return n
			}
		}
		if pushName == "" {
			pushName = info.PushName
		}
	}
	if pushName != "" {
		return "~" + pushName
	}
	if jid.Server == types.DefaultUserServer {
		return "+" + jid.User
	}
	return jid.User
}

func (b *bridge) emitMembers(raw string) {
	jid, err := types.ParseJID(raw)
	if err != nil || jid.Server != types.GroupServer {
		return
	}
	info, err := b.client.GetGroupInfo(b.ctx, jid)
	if err != nil {
		return
	}
	names := []string{}
	isSelf := false
	for _, p := range info.Participants {
		member := b.canonical(p.JID)
		if !p.PhoneNumber.IsEmpty() {
			member = p.PhoneNumber.ToNonAD()
		}
		if member.User == b.selfUser {
			isSelf = true
			continue
		}
		names = append(names, b.memberName(member, ""))
	}
	sort.SliceStable(names, func(i, j int) bool {
		a, c := strings.HasPrefix(names[i], "~"), strings.HasPrefix(names[j], "~")
		if a != c {
			return !a
		}
		return strings.ToLower(strings.TrimPrefix(names[i], "~")) < strings.ToLower(strings.TrimPrefix(names[j], "~"))
	})
	if isSelf {
		names = append(names, "Você")
	}
	b.emit(outEvent{"type": "members", "jid": b.canonical(jid).String(), "names": names})
}

func (b *bridge) emitProfile(raw string) {
	jid, err := types.ParseJID(raw)
	if err != nil || ignored(jid) {
		return
	}
	event := outEvent{"type": "profile", "jid": b.canonical(jid).String()}
	if jid.Server == types.GroupServer {
		info, err := b.client.GetGroupInfo(b.ctx, jid)
		if err != nil {
			b.emit(outEvent{"type": "profile_failed", "jid": b.canonical(jid).String(), "message": err.Error()})
			return
		}
		event["description"] = info.Topic
		event["announce"] = info.IsAnnounce
		event["locked"] = info.IsLocked
		if info.IsEphemeral {
			event["seconds"] = info.DisappearingTimer
		} else {
			event["seconds"] = 0
		}
		if !info.GroupCreated.IsZero() {
			event["created"] = info.GroupCreated.Unix()
		}
		owner := info.OwnerPN
		if owner.IsEmpty() {
			owner = b.canonical(info.OwnerJID)
		}
		if !owner.IsEmpty() {
			if owner.User == b.selfUser {
				event["owner"] = "Você"
			} else {
				event["owner"] = b.memberName(owner.ToNonAD(), "")
			}
		}
		participants := []map[string]any{}
		for _, p := range info.Participants {
			member := b.canonical(p.JID)
			if !p.PhoneNumber.IsEmpty() {
				member = p.PhoneNumber.ToNonAD()
			}
			self := member.User == b.selfUser
			if self {
				event["member"] = true
				event["selfAdmin"] = p.IsAdmin || p.IsSuperAdmin
			}
			name := "Você"
			if !self {
				name = b.memberName(member, p.DisplayName)
			}
			participants = append(participants, map[string]any{
				"jid":   member.String(),
				"name":  name,
				"admin": p.IsAdmin || p.IsSuperAdmin,
				"self":  self,
			})
		}
		event["participants"] = participants
		b.emit(event)
		return
	}
	target := b.canonical(jid)
	if users, err := b.client.GetUserInfo(b.ctx, []types.JID{target}); err == nil {
		for _, user := range users {
			event["about"] = user.Status
			if user.VerifiedName != nil && user.VerifiedName.Details != nil {
				event["business"] = user.VerifiedName.Details.GetVerifiedName()
			}
			break
		}
	}
	b.emit(event)
}

func (b *bridge) refreshNames() {
	b.names.Range(func(key, _ any) bool {
		if jid, err := types.ParseJID(key.(string)); err == nil && jid.Server != types.GroupServer {
			go b.emitName(jid, "")
		}
		return true
	})
}

func (b *bridge) resolveChat(raw string) {
	jid, err := types.ParseJID(raw)
	if err != nil || ignored(jid) {
		return
	}
	canonical := b.canonical(jid)
	if canonical != jid {
		b.emit(outEvent{"type": "merge", "chat": raw, "jid": canonical.String()})
	}
	b.names.Store(canonical.String(), true)
	b.emitName(canonical, "")
	b.emitSettings(canonical)
}

func messageText(m *waE2E.Message) string {
	if m == nil {
		return ""
	}
	switch {
	case m.GetConversation() != "":
		return m.GetConversation()
	case m.GetExtendedTextMessage().GetText() != "":
		return m.GetExtendedTextMessage().GetText()
	case m.GetImageMessage() != nil:
		return withCaption("📷 Foto", m.GetImageMessage().GetCaption())
	case m.GetVideoMessage() != nil:
		return withCaption("🎥 Vídeo", m.GetVideoMessage().GetCaption())
	case m.GetAudioMessage() != nil:
		return "🎤 Áudio"
	case m.GetDocumentMessage() != nil:
		return "📄 " + m.GetDocumentMessage().GetFileName()
	case m.GetStickerMessage() != nil:
		return "Figurinha"
	case m.GetLocationMessage() != nil:
		return "📍 Localização"
	case m.GetContactMessage() != nil:
		return "👤 " + m.GetContactMessage().GetDisplayName()
	case m.GetEphemeralMessage() != nil:
		return messageText(m.GetEphemeralMessage().GetMessage())
	case m.GetViewOnceMessage() != nil:
		return messageText(m.GetViewOnceMessage().GetMessage())
	case m.GetEditedMessage() != nil:
		return messageText(m.GetEditedMessage().GetMessage())
	case m.GetViewOnceMessageV2() != nil:
		return messageText(m.GetViewOnceMessageV2().GetMessage())
	case m.GetDocumentWithCaptionMessage() != nil:
		return messageText(m.GetDocumentWithCaptionMessage().GetMessage())
	case m.GetPtvMessage() != nil:
		return withCaption("🎥 Vídeo", m.GetPtvMessage().GetCaption())
	case m.GetPollCreationMessage() != nil:
		return "📊 " + m.GetPollCreationMessage().GetName()
	case m.GetPollCreationMessageV2() != nil:
		return "📊 " + m.GetPollCreationMessageV2().GetName()
	case m.GetPollCreationMessageV3() != nil:
		return "📊 " + m.GetPollCreationMessageV3().GetName()
	case m.GetContactsArrayMessage() != nil:
		return "👥 " + m.GetContactsArrayMessage().GetDisplayName()
	case m.GetLiveLocationMessage() != nil:
		return "📍 Localização em tempo real"
	case m.GetEventMessage() != nil:
		return "📅 " + m.GetEventMessage().GetName()
	case m.GetGroupInviteMessage() != nil:
		return "👥 Convite para o grupo " + m.GetGroupInviteMessage().GetGroupName()
	case m.GetPollCreationMessageV5() != nil:
		return "📊 " + m.GetPollCreationMessageV5().GetName()
	case m.GetPollCreationMessageV6() != nil:
		return "📊 " + m.GetPollCreationMessageV6().GetName()
	case m.GetPollCreationMessageV4() != nil:
		return messageText(m.GetPollCreationMessageV4().GetMessage())
	case m.GetViewOnceMessageV2Extension() != nil:
		return messageText(m.GetViewOnceMessageV2Extension().GetMessage())
	case m.GetSpoilerMessage() != nil:
		return messageText(m.GetSpoilerMessage().GetMessage())
	case m.GetLottieStickerMessage() != nil:
		return "Figurinha"
	case m.GetInstantImageMessage() != nil:
		return withCaption("📷 Foto", m.GetInstantImageMessage().GetCaption())
	case m.GetPinInChatMessage() != nil:
		if m.GetPinInChatMessage().GetType() == waE2E.PinInChatMessage_UNPIN_FOR_ALL {
			return "📌 Desafixou uma mensagem"
		}
		return "📌 Fixou uma mensagem"
	case m.GetProtocolMessage().GetType() == waE2E.ProtocolMessage_EPHEMERAL_SETTING:
		return ephemeralText(m.GetProtocolMessage().GetEphemeralExpiration())
	case m.GetScheduledCallCreationMessage() != nil:
		return withCaption("📅 Chamada agendada", m.GetScheduledCallCreationMessage().GetTitle())
	case m.GetCallLogMesssage() != nil:
		if m.GetCallLogMesssage().GetIsVideo() {
			return "📹 Chamada de vídeo"
		}
		return "📞 Chamada de voz"
	case m.GetProductMessage() != nil:
		return withCaption("🛍️ Produto", m.GetProductMessage().GetProduct().GetTitle())
	case m.GetOrderMessage() != nil:
		return withCaption("🛒 Pedido", m.GetOrderMessage().GetOrderTitle())
	case m.GetSendPaymentMessage() != nil, m.GetRequestPaymentMessage() != nil:
		return "💰 Pagamento. Abra no celular para ver."
	case m.GetRequestLocationMessage() != nil:
		return "📍 Pedido de localização"
	case m.GetButtonsMessage().GetContentText() != "":
		return m.GetButtonsMessage().GetContentText()
	case m.GetInteractiveMessage().GetBody().GetText() != "":
		return m.GetInteractiveMessage().GetBody().GetText()
	case m.GetListMessage() != nil:
		return firstNonEmpty(m.GetListMessage().GetDescription(), m.GetListMessage().GetTitle())
	case m.GetButtonsResponseMessage().GetSelectedDisplayText() != "":
		return m.GetButtonsResponseMessage().GetSelectedDisplayText()
	case m.GetListResponseMessage() != nil:
		return m.GetListResponseMessage().GetTitle()
	case m.GetTemplateButtonReplyMessage() != nil:
		return m.GetTemplateButtonReplyMessage().GetSelectedDisplayText()
	}
	return ""
}

func ephemeralText(seconds uint32) string {
	if seconds == 0 {
		return "⏱️ Mensagens temporárias desativadas"
	}
	label := fmt.Sprintf("%d dias", seconds/86400)
	switch {
	case seconds < 86400:
		label = fmt.Sprintf("%d horas", max(seconds/3600, 1))
	case seconds == 86400:
		label = "24 horas"
	}
	return "⏱️ Mensagens temporárias ativadas: " + label
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}

func (b *bridge) chatOf(info types.MessageInfo) types.JID {
	chat := b.canonical(info.Chat)
	if chat.Server != types.HiddenUserServer || info.IsGroup {
		return chat
	}
	alt := info.SenderAlt
	if info.IsFromMe {
		alt = info.RecipientAlt
	}
	if alt.Server == types.DefaultUserServer {
		return alt.ToNonAD()
	}
	return chat
}

func (b *bridge) senderOf(info types.MessageInfo) types.JID {
	sender := b.canonical(info.Sender)
	if sender.Server == types.HiddenUserServer && info.SenderAlt.Server == types.DefaultUserServer {
		return info.SenderAlt.ToNonAD()
	}
	return sender
}

func (b *bridge) reconnect() {
	b.connectWithRetry()
}

func captionOf(m *waE2E.Message) string {
	switch {
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetCaption()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetCaption()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetCaption()
	}
	return ""
}

func historyStatus(status waWeb.WebMessageInfo_Status) string {
	switch status {
	case waWeb.WebMessageInfo_READ, waWeb.WebMessageInfo_PLAYED:
		return "read"
	case waWeb.WebMessageInfo_DELIVERY_ACK:
		return "delivered"
	case waWeb.WebMessageInfo_SERVER_ACK:
		return "sent"
	}
	return ""
}

func withCaption(label, caption string) string {
	if caption == "" {
		return label
	}
	return label + " · " + caption
}

func (b *bridge) emitMessage(evt *events.Message, history bool, status ...string) {
	if evt.Info.Chat == types.StatusBroadcastJID {
		b.emitStatus(evt, history)
		return
	}
	chat := b.chatOf(evt.Info)
	if chat.Server == types.NewsletterServer {
		b.emitChannelMessage(evt, history)
		return
	}
	if ignored(chat) {
		return
	}
	if r := evt.Message.GetReactionMessage(); r != nil {
		b.emit(outEvent{"type": "reaction", "chat": chat.String(), "id": r.GetKey().GetID(), "sender": b.senderOf(evt.Info).String(), "fromMe": evt.Info.IsFromMe, "text": r.GetText()})
		return
	}
	if evt.Message.GetPollUpdateMessage() != nil {
		go b.emitPollVote(evt)
		return
	}
	if p := evt.Message.GetProtocolMessage(); p != nil && p.GetType() == waE2E.ProtocolMessage_EPHEMERAL_SETTING {
		b.emit(outEvent{"type": "ephemeral", "chat": chat.String(), "seconds": p.GetEphemeralExpiration()})
	}
	if p := evt.Message.GetProtocolMessage(); p != nil && p.GetType() == waE2E.ProtocolMessage_REVOKE {
		b.emit(outEvent{"type": "revoked", "chat": chat.String(), "id": p.GetKey().GetID(), "fromMe": evt.Info.IsFromMe})
		return
	}
	if p := evt.Message.GetProtocolMessage(); p != nil && p.GetType() == waE2E.ProtocolMessage_MESSAGE_EDIT {
		edited := p.GetEditedMessage()
		if text := messageText(edited); text != "" {
			b.emit(outEvent{"type": "edited", "chat": chat.String(), "id": p.GetKey().GetID(), "text": text, "caption": captionOf(edited)})
		}
		return
	}
	text := messageText(evt.Message)
	if evt.IsViewOnce {
		text = viewOnceText(evt.Message)
	}
	if text == "" {
		return
	}
	media := &mediaInfo{kind: "view_once"}
	if !evt.IsViewOnce {
		media = mediaOf(evt.Message)
		rawStore(evt.Info.ID, evt.Message)
	}
	b.emitInfo(evt.Info, text, history, media, evt.Message, status...)
}

func viewOnceText(m *waE2E.Message) string {
	switch {
	case m.GetVideoMessage() != nil:
		return "Vídeo de visualização única"
	case m.GetAudioMessage() != nil:
		return "Áudio de visualização única"
	case m.GetImageMessage() != nil:
		return "Foto de visualização única"
	}
	return "Mensagem de visualização única"
}

func contextOf(m *waE2E.Message) *waE2E.ContextInfo {
	if m == nil {
		return nil
	}
	switch {
	case m.GetExtendedTextMessage() != nil:
		return m.GetExtendedTextMessage().GetContextInfo()
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetContextInfo()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetContextInfo()
	case m.GetAudioMessage() != nil:
		return m.GetAudioMessage().GetContextInfo()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetContextInfo()
	case m.GetStickerMessage() != nil:
		return m.GetStickerMessage().GetContextInfo()
	case m.GetLocationMessage() != nil:
		return m.GetLocationMessage().GetContextInfo()
	case m.GetContactMessage() != nil:
		return m.GetContactMessage().GetContextInfo()
	case m.GetPtvMessage() != nil:
		return m.GetPtvMessage().GetContextInfo()
	case m.GetContactsArrayMessage() != nil:
		return m.GetContactsArrayMessage().GetContextInfo()
	case m.GetLiveLocationMessage() != nil:
		return m.GetLiveLocationMessage().GetContextInfo()
	case m.GetPollCreationMessage() != nil:
		return m.GetPollCreationMessage().GetContextInfo()
	case m.GetPollCreationMessageV2() != nil:
		return m.GetPollCreationMessageV2().GetContextInfo()
	case m.GetPollCreationMessageV3() != nil:
		return m.GetPollCreationMessageV3().GetContextInfo()
	case m.GetEventMessage() != nil:
		return m.GetEventMessage().GetContextInfo()
	case m.GetGroupInviteMessage() != nil:
		return m.GetGroupInviteMessage().GetContextInfo()
	case m.GetDocumentWithCaptionMessage() != nil:
		return contextOf(m.GetDocumentWithCaptionMessage().GetMessage())
	case m.GetEphemeralMessage() != nil:
		return contextOf(m.GetEphemeralMessage().GetMessage())
	case m.GetViewOnceMessage() != nil:
		return contextOf(m.GetViewOnceMessage().GetMessage())
	}
	return nil
}

func quotedThumb(m *waE2E.Message) []byte {
	switch {
	case m.GetImageMessage() != nil:
		return m.GetImageMessage().GetJPEGThumbnail()
	case m.GetVideoMessage() != nil:
		return m.GetVideoMessage().GetJPEGThumbnail()
	case m.GetDocumentMessage() != nil:
		return m.GetDocumentMessage().GetJPEGThumbnail()
	case m.GetEphemeralMessage() != nil:
		return quotedThumb(m.GetEphemeralMessage().GetMessage())
	case m.GetViewOnceMessage() != nil:
		return quotedThumb(m.GetViewOnceMessage().GetMessage())
	}
	return nil
}

func (b *bridge) addQuote(out outEvent, chat types.JID, msg *waE2E.Message) {
	ctx := contextOf(msg)
	if ctx.GetStanzaID() == "" || ctx.GetQuotedMessage() == nil {
		return
	}
	quoted := ctx.GetQuotedMessage()
	text := messageText(quoted)
	if text == "" {
		text = "Mensagem"
	}
	out["quotedId"] = ctx.GetStanzaID()
	out["quotedText"] = text
	if thumb := quotedThumb(quoted); len(thumb) > 0 {
		out["quotedThumb"] = thumb
	}
	if kind := mediaOf(quoted); kind != nil {
		out["quotedMedia"] = kind.kind
	} else if quoted.GetVideoMessage() != nil {
		out["quotedMedia"] = "video"
	}
	participant, err := types.ParseJID(ctx.GetParticipant())
	if err != nil || participant.User == "" {
		participant = chat
	}
	participant = b.canonical(participant)
	fromMe := participant.User == b.selfUser
	if !fromMe && b.client.Store.LID.User != "" {
		fromMe = participant.User == b.client.Store.LID.User
	}
	out["quotedFromMe"] = fromMe
	out["quotedSender"] = participant.ToNonAD().String()
	if !fromMe {
		out["quotedSenderName"] = b.memberName(participant, "")
	}
}

func (b *bridge) emitInfo(info types.MessageInfo, text string, history bool, media *mediaInfo, msg *waE2E.Message, status ...string) {
	b.emit(b.buildInfo(info, text, history, media, msg, status...))
}

func (b *bridge) buildInfo(info types.MessageInfo, text string, history bool, media *mediaInfo, msg *waE2E.Message, status ...string) outEvent {
	ext := msg.GetExtendedTextMessage()
	chat := b.chatOf(info)
	sender := b.senderOf(info)
	senderName := info.PushName
	if senderName == "" && !info.IsFromMe {
		senderName = b.contactName(sender)
	}
	hint := ""
	if !info.IsGroup && !info.IsFromMe {
		hint = info.PushName
	}
	if chat != types.StatusBroadcastJID {
		b.resolveName(chat, hint)
	}
	out := outEvent{
		"type":       "message",
		"chat":       chat.String(),
		"id":         info.ID,
		"sender":     sender.String(),
		"senderName": senderName,
		"fromMe":     info.IsFromMe,
		"isGroup":    info.IsGroup,
		"text":       text,
		"timestamp":  info.Timestamp.Unix(),
		"history":    history,
	}
	if len(status) > 0 && status[0] != "" {
		out["status"] = status[0]
	}
	if len(status) > 1 && status[1] == "waiting" {
		out["waiting"] = true
	}
	if ext != nil && (ext.GetMatchedText() != "" || ext.GetTitle() != "") {
		out["previewURL"] = ext.GetMatchedText()
		out["previewTitle"] = ext.GetTitle()
		out["previewDescription"] = ext.GetDescription()
		if thumb := ext.GetJPEGThumbnail(); len(thumb) > 0 {
			out["previewThumb"] = thumb
		}
	}
	b.addQuote(out, chat, msg)
	b.addContent(out, info, msg)
	b.addSystemContent(out, info, msg)
	if mentions := b.mentionsOf(msg); len(mentions) > 0 {
		out["mentions"] = mentions
	}
	if media != nil && media.kind == "view_once" {
		out["media"] = media.kind
	} else if media != nil {
		out["media"] = media.kind
		out["caption"] = media.caption
		path, token := b.prepareMedia(info, chat, media, history)
		out["path"] = path
		if token != "" {
			out["download"] = token
		}
		if media.kind == "document" {
			out["fileName"] = media.fileName
		}
		if media.kind == "document" || media.kind == "video" || media.kind == "audio" {
			out["fileSize"] = media.size
		}
		if media.kind == "audio" || media.kind == "video" {
			out["seconds"] = media.seconds
		}
		if media.kind == "audio" {
			out["waveform"] = media.waveform
			out["ptt"] = media.ptt
		}
	}
	return out
}

func (b *bridge) mentionsOf(msg *waE2E.Message) map[string]string {
	jids := contextOf(msg).GetMentionedJID()
	if len(jids) == 0 {
		return nil
	}
	out := map[string]string{}
	for _, raw := range jids {
		jid, err := types.ParseJID(raw)
		if err != nil || jid.User == "" {
			continue
		}
		member := b.canonical(jid)
		name := "Você"
		if member.User != b.selfUser && jid.User != b.client.Store.LID.User {
			name = strings.TrimPrefix(b.memberName(member, ""), "~")
		}
		out[jid.User] = name
		out[member.User] = name
	}
	return out
}

func (b *bridge) handle(raw any) {
	switch evt := raw.(type) {
	case *events.Message:
		b.emitMessage(evt, false)
	case *events.UndecryptableMessage:
		if ignored(b.chatOf(evt.Info)) {
			break
		}
		if evt.UnavailableType == events.UnavailableTypeViewOnce {
			b.emitInfo(evt.Info, viewOnceText(nil), false, &mediaInfo{kind: "view_once"}, nil)
		} else if evt.DecryptFailMode != events.DecryptFailHide {
			b.emitInfo(evt.Info, "⏳ Aguardando mensagem. Isso pode levar alguns instantes.", false, nil, nil, "", "waiting")
		}
	case *events.HistorySync:
		for _, raw := range evt.Data.GetStatusV3Messages() {
			if parsed, err := b.client.ParseWebMessage(types.StatusBroadcastJID, raw); err == nil {
				b.emitStatus(parsed, true)
			}
		}
		for _, conv := range evt.Data.GetConversations() {
			chatJID, err := types.ParseJID(conv.GetID())
			if err != nil {
				continue
			}
			if chatJID == types.StatusBroadcastJID {
				for _, item := range conv.GetMessages() {
					if parsed, err := b.client.ParseWebMessage(chatJID, item.GetMessage()); err == nil {
						b.emitStatus(parsed, true)
					}
				}
				continue
			}
			chat := b.canonical(chatJID)
			if ignored(chat) {
				continue
			}
			if conv.GetName() != "" {
				b.names.Store(chat.String(), true)
				b.emit(outEvent{"type": "chat", "jid": chat.String(), "name": conv.GetName(), "isGroup": chat.Server == types.GroupServer})
			} else {
				b.resolveName(chat, "")
			}
			msgs := conv.GetMessages()
			for i := len(msgs) - 1; i >= 0; i-- {
				parsed, err := b.client.ParseWebMessage(chatJID, msgs[i].GetMessage())
				if err == nil {
					b.emitMessage(parsed, true, historyStatus(msgs[i].GetMessage().GetStatus()))
				}
			}
			if exp := conv.GetEphemeralExpiration(); exp > 0 {
				b.emit(outEvent{"type": "ephemeral", "chat": chat.String(), "seconds": exp})
			}
			if conv.GetUnreadCount() > 0 {
				b.emit(outEvent{"type": "unread", "chat": chat.String(), "count": conv.GetUnreadCount()})
			}
		}
	case *events.MediaRetry:
		go b.handleMediaRetry(evt)
	case *events.GroupInfo:
		go b.handleGroupInfo(evt)
	case *events.JoinedGroup:
		go b.handleJoinedGroup(evt)
	case *events.Presence:
		out := outEvent{"type": "presence", "jid": b.canonical(evt.From).String(), "online": !evt.Unavailable}
		if !evt.LastSeen.IsZero() {
			out["timestamp"] = evt.LastSeen.Unix()
		}
		b.emit(out)
	case *events.ChatPresence:
		chat := b.canonical(evt.Chat)
		if ignored(chat) {
			break
		}
		state := "paused"
		if evt.State == types.ChatPresenceComposing {
			state = "composing"
			if evt.Media == types.ChatPresenceMediaAudio {
				state = "recording"
			}
		}
		b.emit(outEvent{"type": "typing", "chat": chat.String(), "sender": b.canonical(evt.Sender).String(), "status": state})
	case *events.Receipt:
		if evt.Chat == types.StatusBroadcastJID {
			b.statusReceipt(evt)
			break
		}
		status := ""
		switch evt.Type {
		case types.ReceiptTypeDelivered:
			status = "delivered"
		case types.ReceiptTypeRead, types.ReceiptTypeReadSelf:
			status = "read"
		case types.ReceiptTypePlayed:
			status = "played"
		case types.ReceiptTypePlayedSelf:
			status = "read"
		}
		if status != "" && !evt.IsFromMe && evt.Type != types.ReceiptTypeReadSelf && evt.Type != types.ReceiptTypePlayedSelf {
			b.receiptDetail(evt, status)
		}
		if status != "" && evt.IsGroup && !evt.IsFromMe && evt.Type != types.ReceiptTypeReadSelf {
			go b.groupReceipt(evt, status)
		} else if status != "" {
			out := outEvent{"type": "receipt", "chat": b.canonical(evt.Chat).String(), "ids": evt.MessageIDs, "status": status}
			if status == "read" && (evt.IsFromMe || evt.Type == types.ReceiptTypeReadSelf) {
				out["own"] = true
				out["timestamp"] = evt.Timestamp.Unix()
			}
			b.emit(out)
		}
	case *events.PrivacySettings:
		if evt.ReadReceiptsChanged {
			b.emitPrivacy(evt.NewSettings)
		}
	case *events.OfflineSyncCompleted:
		b.emit(outEvent{"type": "offline_synced"})
	case *events.Connected:
		b.emitConnected()
		go b.syncAllSettings()
		go b.emitPrivacy(b.client.GetPrivacySettings(b.ctx))
		go b.refreshBlocklist()
		go b.resyncLocks()
		go b.syncChannels()
	case *events.NewsletterJoin:
		go b.announceChannel(&evt.NewsletterMetadata, true)
	case *events.NewsletterLeave:
		b.emit(outEvent{"type": "deleted", "jid": evt.ID.String()})
	case *events.NewsletterMuteChange:
		b.emit(outEvent{"type": "settings", "jid": evt.ID.String(), "muted": evt.Mute == types.NewsletterMuteOn})
	case *events.NewsletterLiveUpdate:
		b.emitChannelCounts(evt.JID, evt.Messages)
	case *events.Picture:
		go b.fetchAvatar(b.canonical(evt.JID), "")
	case *events.PushName:
		jid := b.canonical(evt.JID)
		if _, known := b.names.Load(jid.String()); known {
			go b.emitName(jid, evt.NewPushName)
		}
	case *events.Contact:
		jid := b.canonical(evt.JID)
		if _, known := b.names.Load(jid.String()); known {
			go b.emitName(jid, "")
		}
	case *events.AppStateSyncComplete:
		b.refreshNames()
		go b.syncAllSettings()
	case *events.Archive:
		b.emitSetting(evt.JID, "archived", evt.Action.GetArchived())
	case *events.ClearChat:
		b.handleClearChat(evt)
	case *events.DeleteForMe:
		b.handleDeleteForMe(evt)
	case *events.Star:
		b.handleStar(evt)
	case *events.Pin:
		b.emitSetting(evt.JID, "pinned", evt.Action.GetPinned())
	case *events.AppState:
		if len(evt.Index) > 1 && evt.Index[0] == appstate.IndexLock && evt.GetLockChatAction() != nil {
			if jid, err := types.ParseJID(evt.Index[1]); err == nil {
				b.emitSetting(jid, "locked", evt.GetLockChatAction().GetLocked())
			}
		}
	case *events.MarkChatAsRead:
		b.emitSetting(evt.JID, "unread", !evt.Action.GetRead())
	case *events.DeleteChat:
		if jid := b.canonical(evt.JID); !ignored(jid) {
			b.emit(outEvent{"type": "deleted", "jid": jid.String()})
		}
	case *events.Blocklist:
		go b.refreshBlocklist()
	case *events.Mute:
		b.emitSetting(evt.JID, "muted", evt.Action.GetMuted())
	case *events.LoggedOut:
		b.emit(outEvent{"type": "logged_out"})
	case *events.StreamReplaced:
		b.emit(outEvent{"type": "replaced"})
	case *events.Disconnected:
		b.emit(outEvent{"type": "disconnected"})
	case *events.KeepAliveTimeout:
		if evt.ErrorCount >= 2 {
			go b.reconnect()
		}
	}
}

type receiptTally struct {
	delivered map[string]bool
	read      map[string]bool
	played    map[string]bool
}

func (b *bridge) groupSize(chat types.JID) int {
	if value, ok := b.groupSizes.Load(chat.String()); ok {
		if c, ok := value.(groupSizeEntry); ok && time.Since(c.at) < 10*time.Minute {
			return c.size
		}
	}
	info, err := b.client.GetGroupInfo(b.ctx, chat)
	if err != nil {
		return 0
	}
	size := max(len(info.Participants)-1, 1)
	b.groupSizes.Store(chat.String(), groupSizeEntry{size: size, at: time.Now()})
	return size
}

func (b *bridge) groupReceipt(evt *events.Receipt, status string) {
	chat := b.canonical(evt.Chat).String()
	size := b.groupSize(evt.Chat)
	if size <= 0 {
		b.emit(outEvent{"type": "receipt", "chat": chat, "ids": evt.MessageIDs, "status": status})
		return
	}
	reader := b.canonical(evt.Sender).User
	byStatus := map[string][]string{}
	b.tallyMu.Lock()
	if b.tally == nil {
		b.tally = map[string]*receiptTally{}
	}
	for _, id := range evt.MessageIDs {
		t := b.tally[id]
		if t == nil {
			t = &receiptTally{delivered: map[string]bool{}, read: map[string]bool{}, played: map[string]bool{}}
			b.tally[id] = t
			b.tallyOrder = append(b.tallyOrder, id)
		}
		t.delivered[reader] = true
		if status == "read" || status == "played" {
			t.read[reader] = true
		}
		if status == "played" {
			t.played[reader] = true
		}
		switch {
		case len(t.played) >= size:
			byStatus["played"] = append(byStatus["played"], id)
		case len(t.read) >= size:
			byStatus["read"] = append(byStatus["read"], id)
		case len(t.delivered) >= size:
			byStatus["delivered"] = append(byStatus["delivered"], id)
		}
	}
	if over := len(b.tallyOrder) - 5000; over > 0 {
		for _, id := range b.tallyOrder[:over] {
			delete(b.tally, id)
		}
		b.tallyOrder = append([]string(nil), b.tallyOrder[over:]...)
	}
	b.tallyMu.Unlock()
	for state, ids := range byStatus {
		b.emit(outEvent{"type": "receipt", "chat": chat, "ids": ids, "status": state})
	}
}

func (b *bridge) emitPrivacy(settings types.PrivacySettings) {
	if settings.ReadReceipts == "" {
		return
	}
	b.emit(outEvent{"type": "privacy", "readReceipts": settings.ReadReceipts != types.PrivacySettingNone})
}

func (b *bridge) emitConnected() {
	id := b.client.Store.ID
	if id == nil {
		return
	}
	b.selfUser = id.User
	b.emit(outEvent{"type": "connected", "jid": id.ToNonAD().String(), "name": b.client.Store.PushName})
}

func (b *bridge) send(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
		return
	}
	msg := &waE2E.Message{Conversation: proto.String(cmd.Text)}
	ctx := b.replyContext(jid, cmd)
	if len(cmd.Mentions) > 0 || cmd.Expiration > 0 {
		if ctx == nil {
			ctx = &waE2E.ContextInfo{}
		}
		ctx.MentionedJID = cmd.Mentions
		if cmd.Expiration > 0 {
			ctx.Expiration = proto.Uint32(cmd.Expiration)
		}
	}
	ctx = markForwarded(ctx, cmd)
	preview := fetchPreview(cmd.Text)
	if ctx != nil || preview != nil {
		ext := &waE2E.ExtendedTextMessage{Text: proto.String(cmd.Text), ContextInfo: ctx}
		if preview != nil {
			ext.MatchedText = proto.String(preview.url)
			ext.Title = proto.String(preview.title)
			ext.Description = proto.String(preview.description)
			ext.PreviewType = waE2E.ExtendedTextMessage_NONE.Enum()
			if len(preview.thumb) > 0 {
				ext.JPEGThumbnail = preview.thumb
			}
		}
		msg = &waE2E.Message{ExtendedTextMessage: ext}
	}
	resp, err := b.client.SendMessage(b.ctx, jid, msg)
	if err != nil {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
		return
	}
	rawStore(resp.ID, msg)
	out := outEvent{"type": "sent", "tempId": cmd.TempID, "id": resp.ID, "chat": cmd.Chat, "timestamp": resp.Timestamp.Unix()}
	if preview != nil {
		out["previewURL"] = preview.url
		out["previewTitle"] = preview.title
		out["previewDescription"] = preview.description
		if len(preview.thumb) > 0 {
			out["previewThumb"] = preview.thumb
		}
	}
	b.emit(out)
}

func (b *bridge) replyContext(chat types.JID, cmd command) *waE2E.ContextInfo {
	if cmd.QuotedID == "" {
		return nil
	}
	participant := chat
	if cmd.QuotedFromMe {
		if id := b.client.Store.ID; id != nil {
			participant = id.ToNonAD()
		}
	} else if parsed, err := types.ParseJID(cmd.QuotedSender); err == nil && parsed.User != "" {
		participant = parsed
	}
	info := &waE2E.ContextInfo{
		StanzaID:      proto.String(cmd.QuotedID),
		Participant:   proto.String(participant.ToNonAD().String()),
		QuotedMessage: b.quotedContent(cmd),
	}
	if cmd.QuotedChat != "" && cmd.QuotedChat != chat.String() {
		info.RemoteJID = proto.String(cmd.QuotedChat)
	}
	return info
}

func stickerData(data []byte) ([]byte, bool, uint32, uint32, error) {
	if len(data) > 12 && string(data[0:4]) == "RIFF" && string(data[8:12]) == "WEBP" {
		animated := bytes.Contains(data[:min(len(data), 4096)], []byte("ANIM"))
		width, height := uint32(512), uint32(512)
		if config, err := xwebp.DecodeConfig(bytes.NewReader(data)); err == nil {
			width, height = uint32(config.Width), uint32(config.Height)
		}
		return data, animated, width, height, nil
	}
	if isGIF(data) {
		if g, err := gif.DecodeAll(bytes.NewReader(data)); err == nil && len(g.Image) > 1 {
			out, err := animatedSticker(g)
			if err != nil {
				return nil, false, 0, 0, err
			}
			return out, true, stickerSide, stickerSide, nil
		}
	}
	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, false, 0, 0, err
	}
	out, err := staticSticker(img)
	if err != nil {
		return nil, false, 0, 0, err
	}
	return out, false, stickerSide, stickerSide, nil
}

func optional(value string) *string {
	if value == "" {
		return nil
	}
	return proto.String(value)
}

func (b *bridge) sendMedia(cmd command) {
	failed := func(err error) {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
	}
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		failed(err)
		return
	}
	data, err := os.ReadFile(cmd.Path)
	if err != nil {
		failed(err)
		return
	}
	animated := false
	if cmd.Kind == "sticker" {
		data, animated, cmd.Width, cmd.Height, err = stickerData(data)
		if err != nil {
			failed(err)
			return
		}
	}
	mediaType := map[string]whatsmeow.MediaType{
		"image":   whatsmeow.MediaImage,
		"sticker": whatsmeow.MediaImage,
		"video":   whatsmeow.MediaVideo,
		"audio":   whatsmeow.MediaAudio,
		"voice":   whatsmeow.MediaAudio,
	}[cmd.Kind]
	if mediaType == "" {
		mediaType = whatsmeow.MediaDocument
	}
	ctx, cancel := context.WithTimeout(b.ctx, 10*time.Minute)
	defer cancel()
	up, err := b.client.Upload(ctx, data, mediaType)
	if err != nil {
		failed(err)
		return
	}
	length := proto.Uint64(up.FileLength)
	var msg *waE2E.Message
	switch cmd.Kind {
	case "image":
		msg = &waE2E.Message{ImageMessage: &waE2E.ImageMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String(cmd.Mime), Caption: optional(cmd.Text), JPEGThumbnail: cmd.Thumb,
			Width: proto.Uint32(cmd.Width), Height: proto.Uint32(cmd.Height),
		}}
	case "video":
		msg = &waE2E.Message{VideoMessage: &waE2E.VideoMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String(cmd.Mime), Caption: optional(cmd.Text), JPEGThumbnail: cmd.Thumb,
			Width: proto.Uint32(cmd.Width), Height: proto.Uint32(cmd.Height), Seconds: proto.Uint32(cmd.Seconds),
		}}
	case "sticker":
		msg = &waE2E.Message{StickerMessage: &waE2E.StickerMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String("image/webp"), Width: proto.Uint32(cmd.Width), Height: proto.Uint32(cmd.Height),
			IsAnimated: proto.Bool(animated),
		}}
	case "voice":
		msg = &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String("audio/ogg; codecs=opus"), Seconds: proto.Uint32(cmd.Seconds), PTT: proto.Bool(true),
			Waveform: cmd.Waveform,
		}}
	case "audio":
		msg = &waE2E.Message{AudioMessage: &waE2E.AudioMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String(cmd.Mime), Seconds: proto.Uint32(cmd.Seconds), PTT: proto.Bool(false),
		}}
	default:
		msg = &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{
			URL: proto.String(up.URL), DirectPath: proto.String(up.DirectPath), MediaKey: up.MediaKey,
			FileEncSHA256: up.FileEncSHA256, FileSHA256: up.FileSHA256, FileLength: length,
			Mimetype: proto.String(cmd.Mime), FileName: proto.String(cmd.FileName), Title: proto.String(cmd.FileName),
			Caption: optional(cmd.Text), JPEGThumbnail: cmd.Thumb,
		}}
	}
	info := markForwarded(b.replyContext(jid, cmd), cmd)
	if cmd.Expiration > 0 {
		if info == nil {
			info = &waE2E.ContextInfo{}
		}
		info.Expiration = proto.Uint32(cmd.Expiration)
	}
	if info != nil {
		switch {
		case msg.ImageMessage != nil:
			msg.ImageMessage.ContextInfo = info
		case msg.VideoMessage != nil:
			msg.VideoMessage.ContextInfo = info
		case msg.StickerMessage != nil:
			msg.StickerMessage.ContextInfo = info
		case msg.AudioMessage != nil:
			msg.AudioMessage.ContextInfo = info
		case msg.DocumentMessage != nil:
			msg.DocumentMessage.ContextInfo = info
		}
	}
	resp, err := b.client.SendMessage(b.ctx, jid, msg)
	if err != nil {
		failed(err)
		return
	}
	rawStore(resp.ID, msg)
	out := outEvent{"type": "sent", "tempId": cmd.TempID, "id": resp.ID, "chat": cmd.Chat, "timestamp": resp.Timestamp.Unix()}
	ext := map[string]string{"image": ".jpg", "sticker": ".webp", "voice": ".ogg", "video": ".mp4"}[cmd.Kind]
	if cmd.Kind == "audio" {
		ext = strings.ToLower(filepath.Ext(cmd.Path))
	}
	if ext != "" {
		saved := filepath.Join(b.mediaDir, safeName(cmd.Chat, resp.ID)+ext)
		if writeFile(saved, data) == nil {
			out["path"] = saved
		}
	}
	b.emit(out)
}

func (b *bridge) react(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	sender := types.EmptyJID
	if !cmd.FromMe && cmd.Sender != "" {
		if parsed, err := types.ParseJID(cmd.Sender); err == nil {
			sender = parsed
		}
	}
	if _, err := b.client.SendMessage(b.ctx, chat, b.client.BuildReaction(chat, sender, cmd.ID, cmd.Text)); err != nil {
		b.fail("react", err)
	}
}

func (b *bridge) edit(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil || cmd.ID == "" || cmd.Text == "" {
		return
	}
	content := b.editContent(cmd)
	if _, err := b.client.SendMessage(b.ctx, chat, b.client.BuildEdit(chat, cmd.ID, content)); err != nil {
		b.emit(outEvent{"type": "edit_failed", "chat": cmd.Chat, "id": cmd.ID, "message": err.Error()})
	}
}

func (b *bridge) revoke(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	if cmd.ID != "" {
		if err := b.revokeOne(chat, cmd); err != nil {
			b.fail("revoke", err)
		}
		return
	}
	for _, id := range cmd.IDs {
		if _, err := b.client.RevokeMessage(b.ctx, chat, id); err != nil {
			b.fail("revoke", err)
		}
	}
}

func (b *bridge) markRead(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil || len(cmd.IDs) == 0 {
		return
	}
	sender := chat
	if cmd.Sender != "" {
		if s, err := types.ParseJID(cmd.Sender); err == nil {
			sender = s
		}
	}
	if err := b.client.MarkRead(b.ctx, cmd.IDs, time.Now(), chat, sender); err != nil {
		b.fail("mark_read", err)
	}
}

func (b *bridge) setPresence(cmd command) {
	state := types.PresenceUnavailable
	if cmd.Value {
		state = types.PresenceAvailable
	}
	if b.client.Store.PushName == "" {
		return
	}
	b.client.SendPresence(b.ctx, state)
}

func (b *bridge) subscribe(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil || jid.Server != types.DefaultUserServer {
		return
	}
	b.client.SubscribePresence(b.ctx, jid)
}

func (b *bridge) typing(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	state, media := types.ChatPresencePaused, types.ChatPresenceMediaText
	if cmd.Value {
		state = types.ChatPresenceComposing
		if cmd.Kind == "audio" {
			media = types.ChatPresenceMediaAudio
		}
	}
	b.client.SendChatPresence(b.ctx, jid, state, media)
}

func (b *bridge) markPlayed(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil || len(cmd.IDs) == 0 {
		return
	}
	sender := chat
	if cmd.Sender != "" {
		if s, err := types.ParseJID(cmd.Sender); err == nil {
			sender = s
		}
	}
	if err := b.client.MarkRead(b.ctx, cmd.IDs, time.Now(), chat, sender, types.ReceiptTypePlayed); err != nil {
		b.fail("played", err)
	}
}

func (b *bridge) fetchAvatar(jid types.JID, existingID string) {
	if jid.Server == types.NewsletterServer {
		if meta, err := b.client.GetNewsletterInfo(b.ctx, jid); err == nil {
			b.channelAvatar(meta, existingID)
		}
		return
	}
	if ignored(jid) {
		return
	}
	b.avatarSlot <- struct{}{}
	defer func() { <-b.avatarSlot }()
	info, err := b.client.GetProfilePictureInfo(b.ctx, jid, &whatsmeow.GetProfilePictureParams{Preview: true, ExistingID: existingID})
	if errors.Is(err, whatsmeow.ErrProfilePictureNotSet) || errors.Is(err, whatsmeow.ErrProfilePictureUnauthorized) {
		os.Remove(b.avatarPath(jid))
		b.emit(outEvent{"type": "avatar", "jid": jid.String(), "pictureId": "", "path": ""})
		return
	}
	if err != nil || info == nil || info.URL == "" {
		return
	}
	path := b.avatarPath(jid)
	if err := download(b.ctx, info.URL, path); err != nil {
		return
	}
	b.emit(outEvent{"type": "avatar", "jid": jid.String(), "pictureId": info.ID, "path": path})
}

func (b *bridge) avatarPath(jid types.JID) string {
	return filepath.Join(b.avatarDir, jid.String()+".jpg")
}

func download(ctx context.Context, url, path string) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("status %d", resp.StatusCode)
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".avatar-*")
	if err != nil {
		return err
	}
	if _, err := io.Copy(tmp, resp.Body); err != nil {
		tmp.Close()
		os.Remove(tmp.Name())
		return err
	}
	tmp.Close()
	return os.Rename(tmp.Name(), path)
}

func (b *bridge) emitContacts() {
	all, err := b.client.Store.Contacts.GetAllContacts(b.ctx)
	if err != nil {
		b.fail("contacts", err)
		return
	}
	seen := map[string]bool{}
	list := []map[string]string{}
	for jid, info := range all {
		name := info.FullName
		if name == "" {
			name = info.FirstName
		}
		if name == "" {
			continue
		}
		canonical := b.canonical(jid)
		if ignored(canonical) || canonical.User == b.selfUser {
			continue
		}
		key := canonical.String()
		if seen[key] {
			continue
		}
		seen[key] = true
		list = append(list, map[string]string{"jid": key, "name": name})
	}
	b.emit(outEvent{"type": "contacts", "contacts": list})
}

func (b *bridge) dispatch(cmd command) {
	if !b.commandChatValid(cmd) {
		return
	}
	switch cmd.Cmd {
	case "send":
		go b.send(cmd)
	case "react":
		go b.react(cmd)
	case "revoke":
		go b.revoke(cmd)
	case "edit":
		go b.edit(cmd)
	case "members":
		go b.emitMembers(cmd.Chat)
	case "profile":
		go b.emitProfile(cmd.Chat)
	case "send_media":
		go b.sendMedia(cmd)
	case "mark_read":
		go b.markRead(cmd)
	case "played":
		go b.markPlayed(cmd)
	case "presence":
		go b.setPresence(cmd)
	case "forward":
		go b.forward(cmd)
	case "delete_for_me":
		go b.deleteForMe(cmd)
	case "clear":
		go b.clearChat(cmd)
	case "lock":
		go b.lockChat(cmd)
	case "check_number":
		go b.checkNumber(cmd)
	case "pair_phone":
		go b.pairPhone(cmd)
	case "set_name":
		go b.setOwnName(cmd)
	case "set_about":
		go b.setOwnAbout(cmd)
	case "set_photo":
		go b.setOwnPhoto(cmd)
	case "privacy":
		go b.privacy(cmd)
	case "history":
		go b.requestHistory(cmd)
	case "pin_msg":
		go b.pinMessage(cmd)
	case "star":
		go b.starMessage(cmd)
	case "poll_create":
		go b.createPoll(cmd)
	case "poll_vote":
		go b.votePoll(cmd)
	case "send_contact":
		go b.sendContact(cmd)
	case "send_location":
		go b.sendLocation(cmd)
	case "ephemeral":
		go b.setEphemeral(cmd)
	case "group_create":
		go b.createGroup(cmd)
	case "group_name", "group_topic", "group_setting", "group_leave", "group_photo", "group_members":
		go b.updateGroup(cmd)
	case "group_invite":
		go b.groupInvite(cmd)
	case "group_join":
		go b.joinGroup(cmd)
	case "status_seen":
		go b.statusSeen(cmd)
	case "status_text":
		go b.postTextStatus(cmd)
	case "status_delete":
		go b.deleteStatus(cmd)
	case "channel_follow":
		go b.followChannel(cmd)
	case "channel_unfollow":
		go b.unfollowChannel(cmd)
	case "channel_mute":
		go b.muteChannel(cmd)
	case "channel_react":
		go b.reactChannel(cmd)
	case "channel_open":
		go b.openChannel(cmd)
	case "channel_viewed":
		go b.channelViewed(cmd)
	case "channel_older":
		go b.olderChannelMessages(cmd)
	case "subscribe":
		go b.subscribe(cmd)
	case "typing":
		go b.typing(cmd)
	case "download":
		go b.downloadToken(cmd.Text)
	case "delete":
		go b.deleteChat(cmd)
	case "contacts":
		go b.emitContacts()
	case "block":
		go b.block(cmd)
	case "archive", "pin", "mute", "read":
		go b.changeSetting(cmd)
	case "resolve":
		go b.resolveChat(cmd.Chat)
	case "resolve_all":
		go b.resolveAll(cmd.IDs)
	case "reconnect":
		go b.reconnect()
	case "avatar":
		if jid, err := types.ParseJID(cmd.Chat); err == nil {
			go b.fetchAvatar(jid, cmd.PictureID)
		}
	case "logout":
		go func() {
			b.logout()
			if b.client.Store.ID == nil {
				os.Exit(0)
			}
		}()
	}
}

func main() {
	args := os.Args[1:]
	if len(args) == 1 && args[0] != "serve" && !strings.HasPrefix(args[0], "-") {
		runBridge(args[0])
		return
	}
	if len(args) > 0 && args[0] == "serve" {
		args = args[1:]
	}
	runHeadless(args)
}

func openBridge(dbPath string, sink func(outEvent)) (*bridge, error) {
	ctx := context.Background()
	b := &bridge{ctx: ctx, avatarSlot: make(chan struct{}, 4), sink: sink}
	b.avatarDir = filepath.Join(filepath.Dir(dbPath), "avatars")
	os.MkdirAll(b.avatarDir, 0o755)
	b.mediaDir = filepath.Join(filepath.Dir(dbPath), "media")
	b.mediaSlot = make(chan struct{}, 3)
	os.MkdirAll(b.mediaDir, 0o755)
	logger := waLog.Noop
	store.SetOSInfo("WattApp (macOS)", [3]uint32{1, 0, 0})
	store.DeviceProps.PlatformType = waCompanionReg.DeviceProps_DESKTOP.Enum()

	dsn := "file:" + dbPath + "?_foreign_keys=on"
	container, err := sqlstore.New(ctx, "sqlite3", dsn, logger)
	if err != nil {
		b.fail("database", err)
		return nil, err
	}
	if db, err := sql.Open("sqlite3", dsn+"&mode=ro"); err == nil {
		b.db = db
	} else {
		b.fail("database", err)
	}
	openRawStore(dbPath)
	device, err := container.GetFirstDevice(ctx)
	if err != nil {
		b.fail("device", err)
		return nil, err
	}
	b.client = whatsmeow.NewClient(device, logger)
	b.client.EmitAppStateEventsOnFullSync = true
	b.client.AutomaticMessageRerequestFromPhone = true
	b.client.AddEventHandler(b.handle)
	return b, nil
}

func (b *bridge) start() error {
	if b.client.Store.ID != nil {
		if err := b.client.Connect(); err != nil {
			b.fail("connect", err)
			go b.connectWithRetry()
		}
		return nil
	}
	qr, err := b.client.GetQRChannel(b.ctx)
	if err != nil {
		b.fail("pair", err)
		return err
	}
	if err := b.client.Connect(); err != nil {
		b.fail("connect", err)
		return err
	}
	for item := range qr {
		switch item.Event {
		case "code":
			b.emit(outEvent{"type": "qr", "code": item.Code})
		case "success":
			b.emit(outEvent{"type": "paired"})
		case "timeout":
			b.emit(outEvent{"type": "qr_timeout"})
		default:
			if item.Error != nil {
				b.fail("pair", item.Error)
			}
		}
	}
	return nil
}
