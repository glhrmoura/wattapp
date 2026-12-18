package main

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/jpeg"
	"log"
	"mime"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
)

type hub struct {
	mu   sync.Mutex
	next int
	subs map[int]chan inEvent
}

func (h *hub) subscribe() (int, chan inEvent) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.next++
	ch := make(chan inEvent, 4096)
	h.subs[h.next] = ch
	return h.next, ch
}

func (h *hub) unsubscribe(id int) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if ch, ok := h.subs[id]; ok {
		close(ch)
		delete(h.subs, id)
	}
}

func (h *hub) publish(e inEvent) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for id, ch := range h.subs {
		select {
		case ch <- e:
		default:
			log.Printf("event subscriber %d fell behind; closing its stream", id)
			close(ch)
			delete(h.subs, id)
		}
	}
}

type headless struct {
	b       *bridge
	store   *stateStore
	hub     *hub
	dataDir string
	token   string
	tempSeq atomic.Int64
	loginMu sync.Mutex
	logging bool
}

func defaultDataDir() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Library", "Application Support", "WattApp Headless")
}

func runHeadless(args []string) {
	flags := flag.NewFlagSet("serve", flag.ExitOnError)
	dataDir := flags.String("data", defaultDataDir(), "data directory (session, media, state)")
	addr := flags.String("addr", "127.0.0.1:8484", "loopback address to listen on")
	flags.Parse(args)

	host, _, err := net.SplitHostPort(*addr)
	if err != nil || !(host == "127.0.0.1" || host == "localhost" || host == "::1") {
		log.Fatalf("addr must be a loopback address, got %q", *addr)
	}
	if err := os.MkdirAll(filepath.Join(*dataDir, "outgoing"), 0o700); err != nil {
		log.Fatal(err)
	}
	token, err := loadToken(*dataDir)
	if err != nil {
		log.Fatal(err)
	}
	b, err := openBridge(filepath.Join(*dataDir, "whatsapp.db"), nil)
	if err != nil {
		log.Fatal(err)
	}
	h := &headless{b: b, store: newStateStore(filepath.Join(*dataDir, "state.json")), hub: &hub{subs: map[int]chan inEvent{}}, dataDir: *dataDir, token: token}
	b.sink = h.ingest
	go h.store.persistLoop()
	go h.login()

	listener, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("wattapp headless listening on http://%s (data: %s)", *addr, *dataDir)
	log.Fatal(http.Serve(listener, h.routes()))
}

func loadToken(dir string) (string, error) {
	path := filepath.Join(dir, "token")
	if data, err := os.ReadFile(path); err == nil && len(bytes.TrimSpace(data)) > 0 {
		return string(bytes.TrimSpace(data)), nil
	}
	raw := make([]byte, 24)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	token := hex.EncodeToString(raw)
	return token, os.WriteFile(path, []byte(token+"\n"), 0o600)
}

func (h *headless) ingest(e outEvent) {
	data, err := json.Marshal(e)
	if err != nil {
		return
	}
	var evt inEvent
	if json.Unmarshal(data, &evt) != nil {
		return
	}
	evt.Raw = outEvent{}
	for key, value := range e {
		if key != "previewThumb" && key != "quotedThumb" && key != "waveform" {
			evt.Raw[key] = value
		}
	}
	if evt.Type == "error" {
		log.Printf("bridge error: %s", evt.Message)
	}
	h.store.apply(evt)
	h.hub.publish(evt)
}

func (h *headless) login() {
	h.loginMu.Lock()
	if h.logging {
		h.loginMu.Unlock()
		return
	}
	h.logging = true
	h.loginMu.Unlock()
	defer func() {
		h.loginMu.Lock()
		h.logging = false
		h.loginMu.Unlock()
	}()
	if h.b.client.IsConnected() && h.b.client.Store.ID == nil {
		h.b.client.Disconnect()
	}
	h.b.start()
}

func (h *headless) await(match func(inEvent) bool, timeout time.Duration, trigger func()) (inEvent, error) {
	id, ch := h.hub.subscribe()
	defer h.hub.unsubscribe(id)
	trigger()
	deadline := time.After(timeout)
	for {
		select {
		case e, ok := <-ch:
			if !ok {
				return inEvent{}, errors.New("event stream overflowed while waiting for WhatsApp")
			}
			if match(e) {
				return e, nil
			}
		case <-deadline:
			return inEvent{}, errors.New("timed out waiting for WhatsApp")
		}
	}
}

func (h *headless) requireConnected() error {
	if h.b.client.Store.ID == nil {
		return errors.New("not logged in: call whatsapp_pair_phone (or POST /pair) first")
	}
	if !h.b.client.IsConnected() {
		return errors.New("not connected to WhatsApp right now, try again in a few seconds")
	}
	return nil
}

func (h *headless) resolveChat(input string) (string, error) {
	input = strings.TrimSpace(input)
	if input == "" {
		return "", errors.New("chat is required")
	}
	if strings.Contains(input, "@") {
		jid, err := types.ParseJID(input)
		if err != nil {
			return "", err
		}
		return h.b.canonical(jid).String(), nil
	}
	digits := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		if r == '+' || r == ' ' || r == '-' || r == '(' || r == ')' {
			return -1
		}
		return 'x'
	}, input)
	if len(digits) >= 8 && !strings.Contains(digits, "x") {
		return digits + "@" + types.DefaultUserServer, nil
	}
	query := fold(input)
	var exact, partial []*storedChat
	for _, c := range h.store.allChats() {
		name := fold(c.Name)
		if name == query {
			exact = append(exact, c)
		} else if strings.Contains(name, query) {
			partial = append(partial, c)
		}
	}
	matches := exact
	if len(matches) == 0 {
		matches = partial
	}
	if len(matches) == 0 {
		for _, c := range h.contactList() {
			if fold(c["name"]) == query {
				return c["jid"], nil
			}
			if strings.Contains(fold(c["name"]), query) {
				matches = append(matches, &storedChat{JID: c["jid"], Name: c["name"]})
			}
		}
	}
	switch len(matches) {
	case 0:
		return "", fmt.Errorf("no chat or contact matches %q", input)
	case 1:
		return matches[0].JID, nil
	}
	names := []string{}
	for i, c := range matches {
		if i == 10 {
			names = append(names, "...")
			break
		}
		names = append(names, fmt.Sprintf("%s (%s)", c.Name, c.JID))
	}
	return "", fmt.Errorf("%q is ambiguous, use one of: %s", input, strings.Join(names, "; "))
}

func (h *headless) contactList() []map[string]string {
	all, err := h.b.client.Store.Contacts.GetAllContacts(h.b.ctx)
	if err != nil {
		return nil
	}
	seen := map[string]bool{}
	list := []map[string]string{}
	for jid, info := range all {
		name := info.FullName
		if name == "" {
			name = info.FirstName
		}
		if name == "" {
			name = info.PushName
		}
		if name == "" {
			continue
		}
		canonical := h.b.canonical(jid)
		if ignored(canonical) || seen[canonical.String()] {
			continue
		}
		seen[canonical.String()] = true
		list = append(list, map[string]string{"jid": canonical.String(), "name": name})
	}
	return list
}

func (h *headless) newTempID() string {
	return fmt.Sprintf("hl-%d-%d", time.Now().UnixNano(), h.tempSeq.Add(1))
}

func (h *headless) withQuote(cmd *command, chat, replyTo string) error {
	if replyTo == "" {
		return nil
	}
	m, ok := h.store.message(chat, replyTo)
	if !ok {
		return fmt.Errorf("message %s not found in %s", replyTo, chat)
	}
	cmd.QuotedID, cmd.QuotedSender, cmd.QuotedFromMe = m.ID, m.Sender, m.FromMe
	cmd.QuotedText = m.Text
	return nil
}

func (h *headless) sendAndWait(cmd command, pending pendingSend) (map[string]any, error) {
	cmd.TempID = h.newTempID()
	h.store.addPending(cmd.TempID, pending)
	e, err := h.await(func(e inEvent) bool {
		return (e.Type == "sent" || e.Type == "send_failed") && e.TempID == cmd.TempID
	}, 10*time.Minute, func() { h.b.dispatch(cmd) })
	if err != nil {
		return nil, err
	}
	if e.Type == "send_failed" {
		return nil, errors.New(e.Message)
	}
	out := map[string]any{"id": e.ID, "chat": e.Chat, "timestamp": e.Timestamp}
	if e.Path != "" {
		out["path"] = e.Path
	}
	return out, nil
}

func (h *headless) sendText(chatInput, text, replyTo string) (map[string]any, error) {
	if err := h.requireConnected(); err != nil {
		return nil, err
	}
	if strings.TrimSpace(text) == "" {
		return nil, errors.New("text is required")
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return nil, err
	}
	cmd := command{Cmd: "send", Chat: chat, Text: text}
	if err := h.withQuote(&cmd, chat, replyTo); err != nil {
		return nil, err
	}
	return h.sendAndWait(cmd, pendingSend{chat: chat, text: text, quoted: replyTo})
}

func (h *headless) sendFile(chatInput, path, caption, kind, replyTo string) (map[string]any, error) {
	if err := h.requireConnected(); err != nil {
		return nil, err
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return nil, err
	}
	path, err = filepath.Abs(path)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(path)
	if err != nil {
		return nil, err
	}
	if info.IsDir() {
		return nil, errors.New("path is a directory")
	}
	if info.Size() > 100*1024*1024 {
		return nil, errors.New("file is larger than 100 MB")
	}
	mimeType := mime.TypeByExtension(strings.ToLower(filepath.Ext(path)))
	if mimeType == "" {
		head := make([]byte, 512)
		if f, err := os.Open(path); err == nil {
			n, _ := f.Read(head)
			f.Close()
			mimeType = http.DetectContentType(head[:n])
		}
	}
	mimeType = strings.Split(mimeType, ";")[0]
	if kind == "" {
		switch {
		case mimeType == "image/webp":
			kind = "sticker"
		case strings.HasPrefix(mimeType, "image/") && mimeType != "image/gif" && mimeType != "image/svg+xml":
			kind = "image"
		case strings.HasPrefix(mimeType, "video/"):
			kind = "video"
		case strings.HasPrefix(mimeType, "audio/"):
			kind = "audio"
		default:
			kind = "document"
		}
	}
	if kind == "voice" && mimeType != "audio/ogg" && mimeType != "audio/opus" {
		return nil, errors.New("voice notes must be an OGG/Opus file; send it as kind=audio instead")
	}
	cmd := command{Cmd: "send_media", Chat: chat, Path: path, Kind: kind, Mime: mimeType, FileName: filepath.Base(path), Text: caption}
	if kind == "image" {
		if w, ht, thumb, err := imageInfo(path); err == nil {
			cmd.Width, cmd.Height, cmd.Thumb = w, ht, thumb
		}
	}
	if err := h.withQuote(&cmd, chat, replyTo); err != nil {
		return nil, err
	}
	label := map[string]string{"image": "📷 Foto", "video": "🎥 Vídeo", "audio": "🎤 Áudio", "voice": "🎤 Áudio", "sticker": "Figurinha"}[kind]
	if label == "" {
		label = "📄 " + filepath.Base(path)
	}
	return h.sendAndWait(cmd, pendingSend{chat: chat, text: withCaption(label, caption), media: kind, quoted: replyTo})
}

func imageInfo(path string) (uint32, uint32, []byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return 0, 0, nil, err
	}
	defer f.Close()
	img, _, err := image.Decode(f)
	if err != nil {
		return 0, 0, nil, err
	}
	bounds := img.Bounds()
	w, ht := bounds.Dx(), bounds.Dy()
	scale := 72.0 / float64(max(w, ht))
	if scale > 1 {
		scale = 1
	}
	tw, th := max(1, int(float64(w)*scale)), max(1, int(float64(ht)*scale))
	thumb := image.NewRGBA(image.Rect(0, 0, tw, th))
	for y := 0; y < th; y++ {
		for x := 0; x < tw; x++ {
			thumb.Set(x, y, img.At(bounds.Min.X+x*w/tw, bounds.Min.Y+y*ht/th))
		}
	}
	var buf bytes.Buffer
	if err := jpeg.Encode(&buf, thumb, &jpeg.Options{Quality: 70}); err != nil {
		return uint32(w), uint32(ht), nil, nil
	}
	return uint32(w), uint32(ht), buf.Bytes(), nil
}

func (h *headless) findMessage(chatInput, id string) (string, storedMessage, error) {
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return "", storedMessage{}, err
	}
	m, ok := h.store.message(chat, id)
	if !ok {
		return chat, storedMessage{}, fmt.Errorf("message %s not found in %s", id, chat)
	}
	return chat, m, nil
}

func (h *headless) react(chatInput, id, emoji string) error {
	if err := h.requireConnected(); err != nil {
		return err
	}
	chat, m, err := h.findMessage(chatInput, id)
	if err != nil {
		return err
	}
	h.b.dispatch(command{Cmd: "react", Chat: chat, ID: id, Sender: m.Sender, FromMe: m.FromMe, Text: emoji})
	return nil
}

func (h *headless) edit(chatInput, id, text string) error {
	if err := h.requireConnected(); err != nil {
		return err
	}
	chat, m, err := h.findMessage(chatInput, id)
	if err != nil {
		return err
	}
	if !m.FromMe {
		return errors.New("only your own messages can be edited")
	}
	if strings.TrimSpace(text) == "" {
		return errors.New("text is required")
	}
	_, err = h.await(func(e inEvent) bool {
		return e.Type == "edit_failed" && e.ID == id
	}, 4*time.Second, func() { h.b.dispatch(command{Cmd: "edit", Chat: chat, ID: id, Text: text}) })
	if err == nil {
		return errors.New("WhatsApp rejected the edit")
	}
	h.ingest(outEvent{"type": "edited", "chat": chat, "id": id, "text": text})
	return nil
}

func (h *headless) revoke(chatInput, id string) error {
	if err := h.requireConnected(); err != nil {
		return err
	}
	chat, m, err := h.findMessage(chatInput, id)
	if err != nil {
		return err
	}
	if !m.FromMe && !strings.HasSuffix(chat, "@g.us") {
		return errors.New("only your own messages can be deleted for everyone")
	}
	parsed, err := types.ParseJID(chat)
	if err != nil {
		return err
	}
	if err := h.b.revokeOne(parsed, command{ID: id, FromMe: m.FromMe, Sender: m.Sender}); err != nil {
		return err
	}
	h.ingest(outEvent{"type": "revoked", "chat": chat, "id": id, "fromMe": m.FromMe})
	return nil
}

func (h *headless) markRead(chatInput string) error {
	if err := h.requireConnected(); err != nil {
		return err
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return err
	}
	for sender, ids := range h.store.unreadIncoming(chat) {
		h.b.dispatch(command{Cmd: "mark_read", Chat: chat, IDs: ids, Sender: sender})
	}
	if c, ok := h.store.chatSummary(chat); ok && c.Unread > 0 {
		if err := h.b.changeSettingErr(command{Cmd: "read", Chat: chat, Value: true}); err != nil {
			return err
		}
	}
	h.ingest(outEvent{"type": "settings", "jid": chat, "unread": false})
	return nil
}

type settingsChange struct {
	Archived     *bool `json:"archived"`
	Pinned       *bool `json:"pinned"`
	Muted        *bool `json:"muted"`
	MuteSeconds  int64 `json:"muteSeconds"`
	MarkedUnread *bool `json:"markedUnread"`
	Blocked      *bool `json:"blocked"`
}

func (h *headless) changeSettings(chatInput string, c settingsChange) (chatSummary, error) {
	if err := h.requireConnected(); err != nil {
		return chatSummary{}, err
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return chatSummary{}, err
	}
	if c.Archived != nil {
		if err := h.b.changeSettingErr(command{Cmd: "archive", Chat: chat, Value: *c.Archived}); err != nil {
			return chatSummary{}, fmt.Errorf("archive: %w", err)
		}
		h.ingest(outEvent{"type": "settings", "jid": chat, "archived": *c.Archived})
	}
	if c.Pinned != nil {
		if err := h.b.changeSettingErr(command{Cmd: "pin", Chat: chat, Value: *c.Pinned}); err != nil {
			return chatSummary{}, fmt.Errorf("pin: %w", err)
		}
		h.ingest(outEvent{"type": "settings", "jid": chat, "pinned": *c.Pinned})
	}
	if c.Muted != nil {
		if err := h.b.changeSettingErr(command{Cmd: "mute", Chat: chat, Value: *c.Muted, Duration: c.MuteSeconds}); err != nil {
			return chatSummary{}, fmt.Errorf("mute: %w", err)
		}
		h.ingest(outEvent{"type": "settings", "jid": chat, "muted": *c.Muted})
	}
	if c.MarkedUnread != nil {
		if err := h.b.changeSettingErr(command{Cmd: "read", Chat: chat, Value: !*c.MarkedUnread}); err != nil {
			return chatSummary{}, fmt.Errorf("mark unread: %w", err)
		}
		h.ingest(outEvent{"type": "settings", "jid": chat, "unread": *c.MarkedUnread})
	}
	if c.Blocked != nil {
		_, err := h.await(func(e inEvent) bool {
			return e.Type == "blocklist" || (e.Type == "error" && strings.HasPrefix(e.Message, "block"))
		}, 20*time.Second, func() { go h.b.block(command{Chat: chat, Value: *c.Blocked}) })
		if err != nil {
			return chatSummary{}, err
		}
		if h.store.isBlocked(chat) != *c.Blocked {
			return chatSummary{}, errors.New("WhatsApp did not apply the block change")
		}
	}
	sum, _ := h.store.chatSummary(chat)
	return sum, nil
}

func (h *headless) deleteChat(chatInput string) error {
	if err := h.requireConnected(); err != nil {
		return err
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return err
	}
	if err := h.b.deleteChatErr(command{Chat: chat}); err != nil {
		return err
	}
	h.ingest(outEvent{"type": "deleted", "jid": chat})
	return nil
}

func (h *headless) chatInfo(chatInput string) (map[string]any, error) {
	if err := h.requireConnected(); err != nil {
		return nil, err
	}
	chat, err := h.resolveChat(chatInput)
	if err != nil {
		return nil, err
	}
	e, err := h.await(func(e inEvent) bool {
		return e.Type == "profile" && e.JID == chat
	}, 20*time.Second, func() { h.b.dispatch(command{Cmd: "profile", Chat: chat}) })
	if err != nil {
		return nil, err
	}
	out := map[string]any{"jid": chat, "blocked": h.store.isBlocked(chat)}
	if sum, ok := h.store.chatSummary(chat); ok {
		out["name"], out["isGroup"], out["archived"], out["pinned"], out["muted"], out["avatar"] = sum.Name, sum.IsGroup, sum.Archived, sum.Pinned, sum.Muted, sum.Avatar
	}
	for key, value := range map[string]string{"about": e.About, "business": e.Business, "description": e.Description, "owner": e.Owner} {
		if value != "" {
			out[key] = value
		}
	}
	if e.Created > 0 {
		out["created"] = e.Created
	}
	if len(e.Participants) > 0 {
		out["participants"] = e.Participants
	}
	return out, nil
}

func (h *headless) contacts(query string, limit int) []map[string]string {
	query = fold(query)
	out := []map[string]string{}
	for _, c := range h.contactList() {
		if query != "" && !strings.Contains(fold(c["name"]), query) && !strings.Contains(c["jid"], query) {
			continue
		}
		out = append(out, c)
		if limit > 0 && len(out) >= limit {
			break
		}
	}
	return out
}

func (h *headless) waitForMessages(chatInput string, timeout time.Duration) ([]storedMessage, error) {
	chat := ""
	if chatInput != "" {
		resolved, err := h.resolveChat(chatInput)
		if err != nil {
			return nil, err
		}
		chat = resolved
	}
	id, ch := h.hub.subscribe()
	defer h.hub.unsubscribe(id)
	deadline := time.After(timeout)
	out := []storedMessage{}
	var grace <-chan time.Time
	for {
		select {
		case e, ok := <-ch:
			if !ok {
				return out, nil
			}
			if e.Type != "message" || e.History || e.FromMe || (chat != "" && e.Chat != chat) {
				continue
			}
			if m, ok := h.store.message(e.Chat, e.ID); ok {
				out = append(out, m)
			}
			if grace == nil {
				grace = time.After(1500 * time.Millisecond)
			}
		case <-grace:
			return out, nil
		case <-deadline:
			return out, nil
		}
	}
}

func (h *headless) pairPhone(phone string) (map[string]any, error) {
	if h.b.client.Store.ID != nil {
		return nil, errors.New("already logged in")
	}
	phone = strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, phone)
	if len(phone) < 8 {
		return nil, errors.New("phone must include country and area code, e.g. 5581999999999")
	}
	if h.store.status()["qr"] == nil {
		if _, err := h.await(func(e inEvent) bool { return e.Type == "qr" }, 30*time.Second, func() { go h.login() }); err != nil {
			return nil, err
		}
	}
	code, err := h.b.client.PairPhone(h.b.ctx, phone, true, whatsmeow.PairClientChrome, "Chrome (macOS)")
	if err != nil {
		return nil, err
	}
	return map[string]any{"code": code, "instructions": "On the phone: WhatsApp > Settings > Linked devices > Link a device > Link with phone number instead, then type this code."}, nil
}

func (h *headless) restartLogin() map[string]any {
	if h.b.client.Store.ID == nil {
		go h.login()
		time.Sleep(3 * time.Second)
	}
	return h.store.status()
}

func (h *headless) logout() error {
	if h.b.client.Store.ID == nil {
		return errors.New("not logged in")
	}
	if err := h.b.client.Logout(h.b.ctx); err != nil {
		return err
	}
	h.ingest(outEvent{"type": "logged_out"})
	h.store.reset()
	go func() {
		time.Sleep(500 * time.Millisecond)
		os.Exit(0)
	}()
	return nil
}
