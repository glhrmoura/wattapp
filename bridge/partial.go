package main

import (
	"bytes"
	"context"
	"database/sql"
	"html"
	"image"
	_ "image/gif"
	"image/jpeg"
	_ "image/png"
	"io"
	"net/http"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"

	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/proto/waCommon"
	"go.mau.fi/whatsmeow/proto/waE2E"
	"go.mau.fi/whatsmeow/proto/waSyncAction"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
	"google.golang.org/protobuf/proto"
)

var rawDB *sql.DB

func openRawStore(dbPath string) {
	db, err := sql.Open("sqlite3", "file:"+filepath.Join(filepath.Dir(dbPath), "raw.db")+"?_journal_mode=WAL")
	if err != nil {
		return
	}
	if _, err := db.Exec(`CREATE TABLE IF NOT EXISTS raw (id TEXT PRIMARY KEY, data BLOB NOT NULL, at INTEGER NOT NULL)`); err != nil {
		db.Close()
		return
	}
	db.Exec(`DELETE FROM raw WHERE id NOT IN (SELECT id FROM raw ORDER BY at DESC LIMIT 60000)`)
	rawDB = db
}

func rawStore(id string, msg *waE2E.Message) {
	if rawDB == nil || id == "" || msg == nil {
		return
	}
	data, err := proto.Marshal(msg)
	if err != nil {
		return
	}
	rawDB.Exec(`INSERT OR REPLACE INTO raw (id, data, at) VALUES (?, ?, ?)`, id, data, time.Now().Unix())
}

func rawLoad(id string) *waE2E.Message {
	if rawDB == nil || id == "" {
		return nil
	}
	var data []byte
	if err := rawDB.QueryRow(`SELECT data FROM raw WHERE id = ?`, id).Scan(&data); err != nil {
		return nil
	}
	var msg waE2E.Message
	if proto.Unmarshal(data, &msg) != nil {
		return nil
	}
	return &msg
}

func innerContent(m *waE2E.Message) *waE2E.Message {
	switch {
	case m.GetEphemeralMessage() != nil:
		return innerContent(m.GetEphemeralMessage().GetMessage())
	case m.GetDocumentWithCaptionMessage() != nil:
		return innerContent(m.GetDocumentWithCaptionMessage().GetMessage())
	}
	return m
}

func contextSlot(m *waE2E.Message) **waE2E.ContextInfo {
	switch {
	case m.ExtendedTextMessage != nil:
		return &m.ExtendedTextMessage.ContextInfo
	case m.ImageMessage != nil:
		return &m.ImageMessage.ContextInfo
	case m.VideoMessage != nil:
		return &m.VideoMessage.ContextInfo
	case m.PtvMessage != nil:
		return &m.PtvMessage.ContextInfo
	case m.AudioMessage != nil:
		return &m.AudioMessage.ContextInfo
	case m.DocumentMessage != nil:
		return &m.DocumentMessage.ContextInfo
	case m.StickerMessage != nil:
		return &m.StickerMessage.ContextInfo
	case m.ContactMessage != nil:
		return &m.ContactMessage.ContextInfo
	case m.ContactsArrayMessage != nil:
		return &m.ContactsArrayMessage.ContextInfo
	case m.LocationMessage != nil:
		return &m.LocationMessage.ContextInfo
	case m.LiveLocationMessage != nil:
		return &m.LiveLocationMessage.ContextInfo
	}
	return nil
}

func reusable(id string) *waE2E.Message {
	original := rawLoad(id)
	if original == nil {
		return nil
	}
	m := proto.Clone(innerContent(original)).(*waE2E.Message)
	if m.Conversation != nil {
		m = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: m.Conversation}}
	}
	slot := contextSlot(m)
	if slot == nil {
		return nil
	}
	*slot = nil
	m.MessageContextInfo = nil
	return m
}

func (b *bridge) quotedContent(cmd command) *waE2E.Message {
	if m := reusable(cmd.QuotedID); m != nil {
		return m
	}
	switch cmd.QuotedMedia {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: optional(cmd.QuotedText), JPEGThumbnail: cmd.QuotedThumb}}
	case "video":
		return &waE2E.Message{VideoMessage: &waE2E.VideoMessage{Caption: optional(cmd.QuotedText)}}
	case "sticker":
		return &waE2E.Message{StickerMessage: &waE2E.StickerMessage{}}
	case "audio":
		return &waE2E.Message{AudioMessage: &waE2E.AudioMessage{PTT: proto.Bool(true)}}
	case "document":
		return &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{FileName: proto.String(cmd.QuotedText), Title: proto.String(cmd.QuotedText)}}
	}
	return &waE2E.Message{Conversation: proto.String(cmd.QuotedText)}
}

func (b *bridge) forward(cmd command) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	original := rawLoad(cmd.ID)
	if original == nil || pollOf(original) != nil {
		b.emit(outEvent{"type": "forward_missing", "tempId": cmd.TempID, "chat": cmd.Chat})
		return
	}
	m := proto.Clone(innerContent(original)).(*waE2E.Message)
	if m.Conversation != nil {
		m = &waE2E.Message{ExtendedTextMessage: &waE2E.ExtendedTextMessage{Text: m.Conversation}}
	}
	slot := contextSlot(m)
	if slot == nil {
		b.emit(outEvent{"type": "forward_missing", "tempId": cmd.TempID, "chat": cmd.Chat})
		return
	}
	score := uint32(1)
	if *slot != nil {
		score = (*slot).GetForwardingScore() + 1
	}
	info := &waE2E.ContextInfo{IsForwarded: proto.Bool(true), ForwardingScore: proto.Uint32(score)}
	if cmd.Expiration > 0 {
		info.Expiration = proto.Uint32(cmd.Expiration)
	}
	*slot = info
	m.MessageContextInfo = nil
	resp, err := b.client.SendMessage(b.ctx, jid, m)
	if err != nil {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": err.Error()})
		return
	}
	rawStore(resp.ID, m)
	b.emit(outEvent{"type": "sent", "tempId": cmd.TempID, "id": resp.ID, "chat": cmd.Chat, "timestamp": resp.Timestamp.Unix()})
}

func markForwarded(info *waE2E.ContextInfo, cmd command) *waE2E.ContextInfo {
	if !cmd.Forwarded {
		return info
	}
	if info == nil {
		info = &waE2E.ContextInfo{}
	}
	info.IsForwarded = proto.Bool(true)
	info.ForwardingScore = proto.Uint32(1)
	return info
}

func (b *bridge) editContent(cmd command) *waE2E.Message {
	if cmd.Kind == "" || cmd.Kind == "text" {
		return &waE2E.Message{Conversation: proto.String(cmd.Text)}
	}
	if m := reusable(cmd.ID); m != nil {
		switch {
		case m.ImageMessage != nil:
			m.ImageMessage.Caption = proto.String(cmd.Text)
			return m
		case m.VideoMessage != nil:
			m.VideoMessage.Caption = proto.String(cmd.Text)
			return m
		case m.DocumentMessage != nil:
			m.DocumentMessage.Caption = proto.String(cmd.Text)
			return m
		}
	}
	switch cmd.Kind {
	case "image":
		return &waE2E.Message{ImageMessage: &waE2E.ImageMessage{Caption: proto.String(cmd.Text)}}
	case "video":
		return &waE2E.Message{VideoMessage: &waE2E.VideoMessage{Caption: proto.String(cmd.Text)}}
	default:
		return &waE2E.Message{DocumentMessage: &waE2E.DocumentMessage{Caption: proto.String(cmd.Text)}}
	}
}

var (
	urlPattern  = regexp.MustCompile(`https?://[^\s<>"]+`)
	metaPattern = regexp.MustCompile(`(?is)<meta\s+[^>]*>`)
	attrPattern = regexp.MustCompile(`(?is)(property|name|content)\s*=\s*("([^"]*)"|'([^']*)')`)
	titlePatt   = regexp.MustCompile(`(?is)<title[^>]*>(.*?)</title>`)
)

type linkPreview struct {
	url, title, description string
	thumb                   []byte
}

func fetchLimited(ctx context.Context, url string, limit int64, accept string) ([]byte, string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("User-Agent", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15")
	req.Header.Set("Accept", accept)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 400 {
		return nil, "", io.EOF
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, limit))
	return data, resp.Header.Get("Content-Type"), err
}

func fetchPreview(text string) *linkPreview {
	url := strings.TrimRight(urlPattern.FindString(text), ".,;:!?)]}")
	if url == "" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	page, kind, err := fetchLimited(ctx, url, 512*1024, "text/html,application/xhtml+xml")
	if err != nil || !strings.Contains(kind, "html") {
		return nil
	}
	meta := map[string]string{}
	for _, tag := range metaPattern.FindAllString(string(page), -1) {
		key, value := "", ""
		for _, attr := range attrPattern.FindAllStringSubmatch(tag, -1) {
			v := attr[3] + attr[4]
			if strings.EqualFold(attr[1], "content") {
				value = v
			} else {
				key = strings.ToLower(v)
			}
		}
		if key != "" && value != "" {
			if _, exists := meta[key]; !exists {
				meta[key] = html.UnescapeString(value)
			}
		}
	}
	preview := &linkPreview{url: url, title: meta["og:title"], description: meta["og:description"]}
	if preview.title == "" {
		preview.title = meta["twitter:title"]
	}
	if preview.title == "" {
		if m := titlePatt.FindStringSubmatch(string(page)); m != nil {
			preview.title = strings.TrimSpace(html.UnescapeString(m[1]))
		}
	}
	if preview.description == "" {
		preview.description = meta["description"]
	}
	if preview.title == "" {
		return nil
	}
	imageURL := meta["og:image"]
	if imageURL == "" {
		imageURL = meta["twitter:image"]
	}
	if strings.HasPrefix(imageURL, "//") {
		imageURL = "https:" + imageURL
	} else if strings.HasPrefix(imageURL, "/") {
		if i := strings.Index(url[8:], "/"); i >= 0 {
			imageURL = url[:8+i] + imageURL
		} else {
			imageURL = url + imageURL
		}
	}
	if strings.HasPrefix(imageURL, "http") {
		if data, _, err := fetchLimited(ctx, imageURL, 3*1024*1024, "image/*"); err == nil {
			preview.thumb = thumbnail(data, 160)
		}
	}
	return preview
}

func thumbnail(data []byte, side int) []byte {
	src, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil
	}
	bounds := src.Bounds()
	w, h := bounds.Dx(), bounds.Dy()
	if w == 0 || h == 0 {
		return nil
	}
	scale := float64(side) / float64(max(w, h))
	if scale > 1 {
		scale = 1
	}
	dst := image.NewRGBA(image.Rect(0, 0, max(1, int(float64(w)*scale)), max(1, int(float64(h)*scale))))
	xdraw.ApproxBiLinear.Scale(dst, dst.Bounds(), src, bounds, xdraw.Src, nil)
	var out bytes.Buffer
	if jpeg.Encode(&out, dst, &jpeg.Options{Quality: 75}) != nil {
		return nil
	}
	return out.Bytes()
}

func (b *bridge) revokeOne(chat types.JID, cmd command) error {
	if cmd.FromMe || cmd.Sender == "" {
		_, err := b.client.RevokeMessage(b.ctx, chat, cmd.ID)
		return err
	}
	sender, err := types.ParseJID(cmd.Sender)
	if err != nil {
		return err
	}
	_, err = b.client.SendMessage(b.ctx, chat, b.client.BuildRevoke(chat, sender, cmd.ID))
	return err
}

func (b *bridge) deleteForMe(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	fromMe := "0"
	if cmd.FromMe {
		fromMe = "1"
	}
	participant := "0"
	if chat.Server == types.GroupServer && !cmd.FromMe && cmd.Sender != "" {
		participant = cmd.Sender
	}
	patch := appstate.PatchInfo{
		Type: appstate.WAPatchRegularHigh,
		Mutations: []appstate.MutationInfo{{
			Index:   []string{appstate.IndexDeleteMessageForMe, b.altJID(chat).String(), cmd.ID, fromMe, participant},
			Version: 3,
			Value: &waSyncAction.SyncActionValue{DeleteMessageForMeAction: &waSyncAction.DeleteMessageForMeAction{
				DeleteMedia:      proto.Bool(true),
				MessageTimestamp: proto.Int64(int64(cmd.Seconds)),
			}},
		}},
	}
	if err := b.client.SendAppState(b.ctx, patch); err != nil {
		b.fail("delete_for_me", err)
	}
}

func (b *bridge) clearChat(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	messageRange := &waSyncAction.SyncActionMessageRange{LastMessageTimestamp: proto.Int64(time.Now().Unix())}
	if cmd.ID != "" {
		messageRange.LastMessageTimestamp = proto.Int64(int64(cmd.Seconds))
		messageRange.Messages = []*waSyncAction.SyncActionMessage{{
			Key:       &waCommon.MessageKey{RemoteJID: proto.String(b.altJID(chat).String()), FromMe: proto.Bool(cmd.FromMe), ID: proto.String(cmd.ID)},
			Timestamp: proto.Int64(int64(cmd.Seconds)),
		}}
	}
	patch := appstate.PatchInfo{
		Type: appstate.WAPatchRegularHigh,
		Mutations: []appstate.MutationInfo{{
			Index:   []string{appstate.IndexClearChat, b.altJID(chat).String(), "1", "0"},
			Version: 6,
			Value:   &waSyncAction.SyncActionValue{ClearChatAction: &waSyncAction.ClearChatAction{MessageRange: messageRange}},
		}},
	}
	if err := b.client.SendAppState(b.ctx, patch); err != nil {
		b.fail("clear", err)
	}
}

func (b *bridge) lockChat(cmd command) {
	chat, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return
	}
	patch := appstate.PatchInfo{
		Type: appstate.WAPatchRegularLow,
		Mutations: []appstate.MutationInfo{{
			Index:   []string{appstate.IndexLock, b.altJID(chat).String()},
			Version: 7,
			Value:   &waSyncAction.SyncActionValue{LockChatAction: &waSyncAction.LockChatAction{Locked: proto.Bool(cmd.Value)}},
		}},
	}
	if err := b.client.SendAppState(b.ctx, patch); err != nil {
		b.fail("lock", err)
	}
}

func (b *bridge) handleClearChat(evt *events.ClearChat) {
	chat := b.canonical(evt.JID)
	if ignored(chat) {
		return
	}
	out := outEvent{"type": "cleared", "chat": chat.String()}
	if ts := evt.Action.GetMessageRange().GetLastMessageTimestamp(); ts > 0 {
		out["timestamp"] = ts
	}
	b.emit(out)
}

func (b *bridge) handleDeleteForMe(evt *events.DeleteForMe) {
	chat := b.canonical(evt.ChatJID)
	if ignored(chat) {
		return
	}
	b.emit(outEvent{"type": "deleted_for_me", "chat": chat.String(), "id": evt.MessageID})
}

func (b *bridge) checkNumber(cmd command) {
	digits := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, cmd.Text)
	results, err := b.client.IsOnWhatsApp(b.ctx, []string{"+" + digits})
	if err != nil {
		b.fail("check_number", err)
		return
	}
	out := outEvent{"type": "number_check", "text": digits, "value": false}
	for _, result := range results {
		if result.IsIn {
			out["value"] = true
			out["jid"] = b.canonical(result.JID).String()
		}
	}
	b.emit(out)
}
