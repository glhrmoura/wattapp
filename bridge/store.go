package main

import (
	"encoding/json"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

const maxMessagesPerChat = 500

type inEvent struct {
	Type             string           `json:"type"`
	JID              string           `json:"jid"`
	Chat             string           `json:"chat"`
	ID               string           `json:"id"`
	IDs              []string         `json:"ids"`
	Name             string           `json:"name"`
	IsGroup          bool             `json:"isGroup"`
	Fallback         bool             `json:"fallback"`
	Sender           string           `json:"sender"`
	SenderName       string           `json:"senderName"`
	FromMe           bool             `json:"fromMe"`
	Text             string           `json:"text"`
	Caption          string           `json:"caption"`
	Timestamp        int64            `json:"timestamp"`
	History          bool             `json:"history"`
	Status           string           `json:"status"`
	Media            string           `json:"media"`
	Path             string           `json:"path"`
	FileName         string           `json:"fileName"`
	FileSize         uint64           `json:"fileSize"`
	Seconds          uint32           `json:"seconds"`
	PTT              bool             `json:"ptt"`
	QuotedID         string           `json:"quotedId"`
	QuotedText       string           `json:"quotedText"`
	QuotedSender     string           `json:"quotedSender"`
	QuotedSenderName string           `json:"quotedSenderName"`
	PreviewURL       string           `json:"previewURL"`
	PreviewTitle     string           `json:"previewTitle"`
	Count            int              `json:"count"`
	Archived         *bool            `json:"archived"`
	Pinned           *bool            `json:"pinned"`
	Muted            *bool            `json:"muted"`
	Locked           *bool            `json:"locked"`
	Unread           *bool            `json:"unread"`
	TempID           string           `json:"tempId"`
	Message          string           `json:"message"`
	Code             string           `json:"code"`
	Own              bool             `json:"own"`
	Names            []string         `json:"names"`
	Contacts         []map[string]any `json:"contacts"`
	Participants     []map[string]any `json:"participants"`
	About            string           `json:"about"`
	Business         string           `json:"business"`
	Description      string           `json:"description"`
	Owner            string           `json:"owner"`
	Created          int64            `json:"created"`
	Raw              outEvent         `json:"-"`
}

type storedMessage struct {
	ID               string            `json:"id"`
	Chat             string            `json:"chat"`
	Sender           string            `json:"sender,omitempty"`
	SenderName       string            `json:"senderName,omitempty"`
	FromMe           bool              `json:"fromMe"`
	Text             string            `json:"text"`
	Caption          string            `json:"caption,omitempty"`
	Timestamp        int64             `json:"timestamp"`
	Status           string            `json:"status,omitempty"`
	Media            string            `json:"media,omitempty"`
	Path             string            `json:"path,omitempty"`
	FileName         string            `json:"fileName,omitempty"`
	FileSize         uint64            `json:"fileSize,omitempty"`
	Seconds          uint32            `json:"seconds,omitempty"`
	PTT              bool              `json:"ptt,omitempty"`
	QuotedID         string            `json:"quotedId,omitempty"`
	QuotedText       string            `json:"quotedText,omitempty"`
	QuotedSender     string            `json:"quotedSender,omitempty"`
	QuotedSenderName string            `json:"quotedSenderName,omitempty"`
	PreviewURL       string            `json:"previewURL,omitempty"`
	PreviewTitle     string            `json:"previewTitle,omitempty"`
	Reactions        map[string]string `json:"reactions,omitempty"`
	Edited           bool              `json:"edited,omitempty"`
	Revoked          bool              `json:"revoked,omitempty"`
}

type storedChat struct {
	JID           string           `json:"jid"`
	Name          string           `json:"name"`
	IsGroup       bool             `json:"isGroup"`
	Archived      bool             `json:"archived"`
	Pinned        bool             `json:"pinned"`
	Muted         bool             `json:"muted"`
	Locked        bool             `json:"locked"`
	MarkedUnread  bool             `json:"markedUnread"`
	Unread        int              `json:"unread"`
	LastTimestamp int64            `json:"lastTimestamp"`
	Avatar        string           `json:"avatar,omitempty"`
	Messages      []*storedMessage `json:"messages,omitempty"`
}

type chatSummary struct {
	JID           string `json:"jid"`
	Name          string `json:"name"`
	IsGroup       bool   `json:"isGroup"`
	Archived      bool   `json:"archived"`
	Pinned        bool   `json:"pinned"`
	Muted         bool   `json:"muted"`
	Locked        bool   `json:"locked"`
	Unread        int    `json:"unread"`
	LastTimestamp int64  `json:"lastTimestamp"`
	LastMessage   string `json:"lastMessage,omitempty"`
	LastFromMe    bool   `json:"lastFromMe,omitempty"`
	Avatar        string `json:"avatar,omitempty"`
}

type pendingSend struct {
	chat    string
	text    string
	media   string
	quoted  string
	created time.Time
}

type stateStore struct {
	mu        sync.Mutex
	path      string
	chats     map[string]*storedChat
	blocked   []string
	pending   map[string]pendingSend
	dirty     bool
	Status    string `json:"status"`
	SelfJID   string `json:"selfJid"`
	SelfName  string `json:"selfName"`
	QR        string `json:"qr,omitempty"`
	LastError string `json:"lastError,omitempty"`
	Synced    bool   `json:"synced"`
}

type persisted struct {
	SelfJID  string                 `json:"selfJid"`
	SelfName string                 `json:"selfName"`
	Blocked  []string               `json:"blocked"`
	Chats    map[string]*storedChat `json:"chats"`
}

func newStateStore(path string) *stateStore {
	s := &stateStore{path: path, chats: map[string]*storedChat{}, pending: map[string]pendingSend{}, Status: "starting"}
	if data, err := os.ReadFile(path); err == nil {
		var p persisted
		if json.Unmarshal(data, &p) == nil {
			if p.Chats != nil {
				s.chats = p.Chats
			}
			s.blocked = p.Blocked
			s.SelfJID = p.SelfJID
			s.SelfName = p.SelfName
		}
	}
	return s
}

func (s *stateStore) persistLoop() {
	for range time.Tick(5 * time.Second) {
		s.save()
	}
}

func (s *stateStore) save() {
	s.mu.Lock()
	if !s.dirty {
		s.mu.Unlock()
		return
	}
	data, err := json.Marshal(persisted{SelfJID: s.SelfJID, SelfName: s.SelfName, Blocked: s.blocked, Chats: s.chats})
	s.dirty = false
	s.mu.Unlock()
	if err == nil {
		writeFile(s.path, data)
	}
}

func (s *stateStore) chat(jid string) *storedChat {
	c := s.chats[jid]
	if c == nil {
		c = &storedChat{JID: jid, Name: jid, IsGroup: strings.HasSuffix(jid, "@g.us")}
		if at := strings.Index(jid, "@"); at > 0 && strings.HasSuffix(jid, "@s.whatsapp.net") {
			c.Name = "+" + jid[:at]
		}
		s.chats[jid] = c
	}
	return c
}

func (c *storedChat) find(id string) *storedMessage {
	for i := len(c.Messages) - 1; i >= 0; i-- {
		if c.Messages[i].ID == id {
			return c.Messages[i]
		}
	}
	return nil
}

func (c *storedChat) insert(m *storedMessage) bool {
	if existing := c.find(m.ID); existing != nil {
		if existing.Path == "" {
			existing.Path = m.Path
		}
		if m.Status != "" {
			existing.Status = m.Status
		}
		return false
	}
	idx := sort.Search(len(c.Messages), func(i int) bool { return c.Messages[i].Timestamp > m.Timestamp })
	c.Messages = append(c.Messages, nil)
	copy(c.Messages[idx+1:], c.Messages[idx:])
	c.Messages[idx] = m
	if len(c.Messages) > maxMessagesPerChat {
		c.Messages = c.Messages[len(c.Messages)-maxMessagesPerChat:]
	}
	if m.Timestamp > c.LastTimestamp {
		c.LastTimestamp = m.Timestamp
	}
	return true
}

func (s *stateStore) addPending(tempID string, p pendingSend) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p.created = time.Now()
	s.pending[tempID] = p
}

func (s *stateStore) apply(e inEvent) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.dirty = true
	switch e.Type {
	case "qr":
		s.Status, s.QR = "waiting_for_login", e.Code
	case "qr_timeout":
		s.Status, s.QR = "login_timeout", ""
	case "paired":
		s.Status, s.QR = "paired", ""
	case "connected":
		s.Status, s.QR, s.SelfJID, s.SelfName, s.LastError = "connected", "", e.JID, e.Name, ""
	case "disconnected":
		s.Status = "disconnected"
	case "logged_out":
		s.Status = "logged_out"
	case "offline_synced":
		s.Synced = true
	case "error":
		s.LastError = e.Message
	case "chat":
		c := s.chat(e.JID)
		if !e.Fallback || c.Name == "" || c.Name == c.JID || strings.HasPrefix(c.Name, "+") {
			c.Name = e.Name
		}
		c.IsGroup = e.IsGroup
	case "settings":
		c := s.chat(e.JID)
		if e.Archived != nil {
			c.Archived = *e.Archived
		}
		if e.Pinned != nil {
			c.Pinned = *e.Pinned
		}
		if e.Muted != nil {
			c.Muted = *e.Muted
		}
		if e.Locked != nil {
			c.Locked = *e.Locked
		}
		if e.Unread != nil {
			c.MarkedUnread = *e.Unread
			if !*e.Unread {
				c.Unread = 0
			}
		}
	case "unread":
		s.chat(e.Chat).Unread = e.Count
	case "message":
		c := s.chat(e.Chat)
		m := &storedMessage{
			ID: e.ID, Chat: e.Chat, Sender: e.Sender, SenderName: e.SenderName, FromMe: e.FromMe,
			Text: e.Text, Caption: e.Caption, Timestamp: e.Timestamp, Status: e.Status, Media: e.Media,
			Path: e.Path, FileName: e.FileName, FileSize: e.FileSize, Seconds: e.Seconds, PTT: e.PTT,
			QuotedID: e.QuotedID, QuotedText: e.QuotedText, QuotedSender: e.QuotedSender,
			QuotedSenderName: e.QuotedSenderName, PreviewURL: e.PreviewURL, PreviewTitle: e.PreviewTitle,
		}
		if c.insert(m) && !e.History {
			if e.FromMe {
				c.Unread = 0
			} else {
				c.Unread++
			}
		}
	case "sent":
		p, ok := s.pending[e.TempID]
		if !ok {
			return
		}
		delete(s.pending, e.TempID)
		c := s.chat(e.Chat)
		sent := &storedMessage{ID: e.ID, Chat: e.Chat, Sender: s.SelfJID, FromMe: true, Text: p.text, Timestamp: e.Timestamp, Status: "sent", Media: p.media, Path: e.Path, QuotedID: p.quoted, PreviewURL: e.PreviewURL, PreviewTitle: e.PreviewTitle}
		if p.quoted != "" {
			if q := c.find(p.quoted); q != nil {
				sent.QuotedText, sent.QuotedSender, sent.QuotedSenderName = q.Text, q.Sender, q.SenderName
			}
		}
		c.insert(sent)
		c.Unread = 0
	case "send_failed":
		delete(s.pending, e.TempID)
	case "receipt":
		c := s.chats[e.Chat]
		if c == nil {
			return
		}
		if e.Own {
			c.Unread, c.MarkedUnread = 0, false
			return
		}
		for _, id := range e.IDs {
			if m := c.find(id); m != nil && m.FromMe && m.Status != "read" {
				m.Status = e.Status
			}
		}
	case "reaction":
		c := s.chats[e.Chat]
		if c == nil {
			return
		}
		if m := c.find(e.ID); m != nil {
			sender := e.Sender
			if e.FromMe {
				sender = "me"
			}
			if m.Reactions == nil {
				m.Reactions = map[string]string{}
			}
			if e.Text == "" {
				delete(m.Reactions, sender)
			} else {
				m.Reactions[sender] = e.Text
			}
		}
	case "revoked":
		if c := s.chats[e.Chat]; c != nil {
			if m := c.find(e.ID); m != nil {
				m.Revoked, m.Text, m.Caption, m.Path = true, "Mensagem apagada", "", ""
			}
		}
	case "edited":
		if c := s.chats[e.Chat]; c != nil {
			if m := c.find(e.ID); m != nil {
				m.Text, m.Caption, m.Edited = e.Text, e.Caption, true
			}
		}
	case "media":
		if c := s.chats[e.Chat]; c != nil {
			if m := c.find(e.ID); m != nil {
				m.Path = e.Path
			}
		}
	case "avatar":
		s.chat(e.JID).Avatar = e.Path
	case "deleted":
		delete(s.chats, e.JID)
	case "merge":
		old := s.chats[e.Chat]
		if old == nil || e.Chat == e.JID {
			return
		}
		target := s.chat(e.JID)
		for _, m := range old.Messages {
			m.Chat = e.JID
			target.insert(m)
		}
		target.Unread += old.Unread
		delete(s.chats, e.Chat)
	case "blocklist":
		s.blocked = e.IDs
	default:
		s.dirty = false
	}
}

func (s *stateStore) status() map[string]any {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]any{"status": s.Status, "jid": s.SelfJID, "name": s.SelfName, "synced": s.Synced, "chats": len(s.chats)}
	if s.QR != "" {
		out["qr"] = s.QR
	}
	if s.LastError != "" {
		out["lastError"] = s.LastError
	}
	return out
}

func summarize(c *storedChat) chatSummary {
	out := chatSummary{JID: c.JID, Name: c.Name, IsGroup: c.IsGroup, Archived: c.Archived, Pinned: c.Pinned, Muted: c.Muted, Locked: c.Locked, Unread: c.Unread, LastTimestamp: c.LastTimestamp, Avatar: c.Avatar}
	if c.MarkedUnread && out.Unread == 0 {
		out.Unread = 1
	}
	if n := len(c.Messages); n > 0 {
		last := c.Messages[n-1]
		out.LastMessage, out.LastFromMe = last.Text, last.FromMe
	}
	return out
}

type chatFilter struct {
	Query      string
	UnreadOnly bool
	Archived   string
	Limit      int
}

func (s *stateStore) listChats(f chatFilter) []chatSummary {
	s.mu.Lock()
	defer s.mu.Unlock()
	query := fold(f.Query)
	list := []chatSummary{}
	for _, c := range s.chats {
		if c.LastTimestamp == 0 && query == "" {
			continue
		}
		if f.Archived == "only" && !c.Archived || f.Archived == "exclude" && c.Archived {
			continue
		}
		sum := summarize(c)
		if f.UnreadOnly && sum.Unread == 0 {
			continue
		}
		if query != "" && !strings.Contains(fold(c.Name), query) && !strings.Contains(c.JID, query) {
			continue
		}
		list = append(list, sum)
	}
	sort.Slice(list, func(i, j int) bool {
		if list[i].Pinned != list[j].Pinned {
			return list[i].Pinned
		}
		return list[i].LastTimestamp > list[j].LastTimestamp
	})
	if f.Limit > 0 && len(list) > f.Limit {
		list = list[:f.Limit]
	}
	return list
}

func (s *stateStore) messages(jid string, limit int, before int64) ([]storedMessage, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c := s.chats[jid]
	if c == nil {
		return nil, false
	}
	out := []storedMessage{}
	for i := len(c.Messages) - 1; i >= 0 && len(out) < limit; i-- {
		m := c.Messages[i]
		if before > 0 && m.Timestamp >= before {
			continue
		}
		out = append(out, *m)
	}
	for i, j := 0, len(out)-1; i < j; i, j = i+1, j-1 {
		out[i], out[j] = out[j], out[i]
	}
	return out, true
}

func (s *stateStore) message(jid, id string) (storedMessage, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c := s.chats[jid]; c != nil {
		if m := c.find(id); m != nil {
			return *m, true
		}
	}
	return storedMessage{}, false
}

func (s *stateStore) unreadIncoming(jid string) map[string][]string {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string][]string{}
	c := s.chats[jid]
	if c == nil {
		return out
	}
	n := c.Unread
	if n < 1 {
		n = 1
	}
	count := 0
	for i := len(c.Messages) - 1; i >= 0 && count < n; i-- {
		m := c.Messages[i]
		if m.FromMe {
			continue
		}
		out[m.Sender] = append(out[m.Sender], m.ID)
		count++
	}
	return out
}

func (s *stateStore) chatSummary(jid string) (chatSummary, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	c := s.chats[jid]
	if c == nil {
		return chatSummary{}, false
	}
	return summarize(c), true
}

func (s *stateStore) isBlocked(jid string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, id := range s.blocked {
		if id == jid {
			return true
		}
	}
	return false
}

func (s *stateStore) allChats() []*storedChat {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]*storedChat, 0, len(s.chats))
	for _, c := range s.chats {
		out = append(out, &storedChat{JID: c.JID, Name: c.Name, IsGroup: c.IsGroup, LastTimestamp: c.LastTimestamp})
	}
	return out
}

func fold(v string) string {
	replacer := strings.NewReplacer("á", "a", "à", "a", "â", "a", "ã", "a", "ä", "a", "é", "e", "ê", "e", "è", "e", "í", "i", "ì", "i", "ó", "o", "ô", "o", "õ", "o", "ò", "o", "ú", "u", "ù", "u", "ü", "u", "ç", "c", "ñ", "n")
	return replacer.Replace(strings.ToLower(strings.TrimSpace(v)))
}

func (s *stateStore) reset() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.chats = map[string]*storedChat{}
	s.blocked = nil
	s.SelfJID, s.SelfName, s.dirty = "", "", false
	os.Remove(s.path)
}
