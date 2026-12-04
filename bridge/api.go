package main

import (
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	enc := json.NewEncoder(w)
	enc.SetEscapeHTML(false)
	enc.Encode(v)
}

func writeErr(w http.ResponseWriter, status int, err error) {
	writeJSON(w, status, map[string]string{"error": err.Error()})
}

func loopbackHost(host string) bool {
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	host = strings.Trim(host, "[]")
	return host == "127.0.0.1" || host == "localhost" || host == "::1"
}

func (h *headless) guard(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !loopbackHost(r.Host) {
			writeErr(w, http.StatusForbidden, errors.New("host not allowed"))
			return
		}
		if origin := r.Header.Get("Origin"); origin != "" {
			u, err := url.Parse(origin)
			if err != nil || !loopbackHost(u.Host) {
				writeErr(w, http.StatusForbidden, errors.New("origin not allowed"))
				return
			}
		}
		if r.URL.Path == "/health" {
			next.ServeHTTP(w, r)
			return
		}
		token := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if token == "" {
			token = r.URL.Query().Get("token")
		}
		if subtle.ConstantTimeCompare([]byte(token), []byte(h.token)) != 1 {
			writeErr(w, http.StatusUnauthorized, errors.New("missing or invalid token"))
			return
		}
		next.ServeHTTP(w, r)
	})
}

func decodeBody(r *http.Request, v any) error {
	if r.Body == nil {
		return nil
	}
	data, err := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	if err != nil {
		return err
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}
	return json.Unmarshal(data, v)
}

func queryInt(r *http.Request, key string, fallback int) int {
	if v, err := strconv.Atoi(r.URL.Query().Get(key)); err == nil {
		return v
	}
	return fallback
}

func (h *headless) routes() http.Handler {
	mux := http.NewServeMux()
	ok := map[string]bool{"ok": true}

	mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, h.store.status())
	})
	mux.HandleFunc("POST /login", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, h.restartLogin())
	})
	mux.HandleFunc("POST /pair", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Phone string `json:"phone"`
		}
		if err := decodeBody(r, &body); err != nil {
			writeErr(w, 400, err)
			return
		}
		out, err := h.pairPhone(body.Phone)
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, out)
	})
	mux.HandleFunc("POST /logout", func(w http.ResponseWriter, r *http.Request) {
		if err := h.logout(); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("GET /chats", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		archived := q.Get("archived")
		if archived == "" {
			archived = "exclude"
		}
		writeJSON(w, 200, h.store.listChats(chatFilter{Query: q.Get("q"), UnreadOnly: q.Get("unread") == "1" || q.Get("unread") == "true", Archived: archived, Limit: queryInt(r, "limit", 50)}))
	})
	mux.HandleFunc("GET /chats/{chat}", func(w http.ResponseWriter, r *http.Request) {
		out, err := h.chatInfo(r.PathValue("chat"))
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, out)
	})
	mux.HandleFunc("PATCH /chats/{chat}", func(w http.ResponseWriter, r *http.Request) {
		var body settingsChange
		if err := decodeBody(r, &body); err != nil {
			writeErr(w, 400, err)
			return
		}
		out, err := h.changeSettings(r.PathValue("chat"), body)
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, out)
	})
	mux.HandleFunc("DELETE /chats/{chat}", func(w http.ResponseWriter, r *http.Request) {
		if err := h.deleteChat(r.PathValue("chat")); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("POST /chats/{chat}/read", func(w http.ResponseWriter, r *http.Request) {
		if err := h.markRead(r.PathValue("chat")); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("GET /chats/{chat}/messages", func(w http.ResponseWriter, r *http.Request) {
		chat, err := h.resolveChat(r.PathValue("chat"))
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		msgs, found := h.store.messages(chat, min(max(queryInt(r, "limit", 30), 1), maxMessagesPerChat), int64(queryInt(r, "before", 0)))
		if !found {
			msgs = []storedMessage{}
		}
		writeJSON(w, 200, msgs)
	})
	mux.HandleFunc("POST /chats/{chat}/messages", func(w http.ResponseWriter, r *http.Request) {
		chat := r.PathValue("chat")
		if strings.HasPrefix(r.Header.Get("Content-Type"), "multipart/form-data") {
			path, err := h.saveUpload(r)
			if err != nil {
				writeErr(w, 400, err)
				return
			}
			out, err := h.sendFile(chat, path, r.FormValue("caption"), r.FormValue("kind"), r.FormValue("replyTo"))
			if err != nil {
				writeErr(w, 400, err)
				return
			}
			writeJSON(w, 200, out)
			return
		}
		var body struct {
			Text    string `json:"text"`
			Path    string `json:"path"`
			Caption string `json:"caption"`
			Kind    string `json:"kind"`
			ReplyTo string `json:"replyTo"`
		}
		if err := decodeBody(r, &body); err != nil {
			writeErr(w, 400, err)
			return
		}
		var out map[string]any
		var err error
		if body.Path != "" {
			out, err = h.sendFile(chat, body.Path, body.Caption, body.Kind, body.ReplyTo)
		} else {
			out, err = h.sendText(chat, body.Text, body.ReplyTo)
		}
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, out)
	})
	mux.HandleFunc("PATCH /chats/{chat}/messages/{id}", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Text string `json:"text"`
		}
		if err := decodeBody(r, &body); err != nil {
			writeErr(w, 400, err)
			return
		}
		if err := h.edit(r.PathValue("chat"), r.PathValue("id"), body.Text); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("DELETE /chats/{chat}/messages/{id}", func(w http.ResponseWriter, r *http.Request) {
		if err := h.revoke(r.PathValue("chat"), r.PathValue("id")); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("POST /chats/{chat}/messages/{id}/reactions", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Emoji string `json:"emoji"`
		}
		if err := decodeBody(r, &body); err != nil {
			writeErr(w, 400, err)
			return
		}
		if err := h.react(r.PathValue("chat"), r.PathValue("id"), body.Emoji); err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, ok)
	})
	mux.HandleFunc("GET /contacts", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, 200, h.contacts(r.URL.Query().Get("q"), queryInt(r, "limit", 100)))
	})
	mux.HandleFunc("GET /wait", func(w http.ResponseWriter, r *http.Request) {
		timeout := time.Duration(min(max(queryInt(r, "timeout", 60), 1), 600)) * time.Second
		msgs, err := h.waitForMessages(r.URL.Query().Get("chat"), timeout)
		if err != nil {
			writeErr(w, 400, err)
			return
		}
		writeJSON(w, 200, msgs)
	})
	mux.HandleFunc("GET /files", func(w http.ResponseWriter, r *http.Request) {
		path, err := filepath.Abs(r.URL.Query().Get("path"))
		root, _ := filepath.Abs(h.dataDir)
		if err != nil || !strings.HasPrefix(path, root+string(filepath.Separator)) {
			writeErr(w, 403, errors.New("path outside the data directory"))
			return
		}
		http.ServeFile(w, r, path)
	})
	mux.HandleFunc("GET /events", h.serveEvents)
	mux.HandleFunc("POST /mcp", h.serveMCP)
	mux.HandleFunc("GET /mcp", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(http.StatusMethodNotAllowed)
	})
	mux.HandleFunc("DELETE /mcp", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusMethodNotAllowed)
	})
	return h.guard(mux)
}

func (h *headless) saveUpload(r *http.Request) (string, error) {
	if err := r.ParseMultipartForm(32 << 20); err != nil {
		return "", err
	}
	file, header, err := r.FormFile("file")
	if err != nil {
		return "", err
	}
	defer file.Close()
	name := safeName(fmt.Sprintf("%d", time.Now().UnixNano()), filepath.Base(header.Filename))
	path := filepath.Join(h.dataDir, "outgoing", name)
	out, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return "", err
	}
	defer out.Close()
	if _, err := io.Copy(out, io.LimitReader(file, 100<<20)); err != nil {
		return "", err
	}
	return path, nil
}

func (h *headless) serveEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeErr(w, 500, errors.New("streaming unsupported"))
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	id, ch := h.hub.subscribe()
	defer h.hub.unsubscribe(id)
	fmt.Fprint(w, ": connected\n\n")
	flusher.Flush()
	ping := time.NewTicker(25 * time.Second)
	defer ping.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-ping.C:
			fmt.Fprint(w, ": ping\n\n")
			flusher.Flush()
		case e := <-ch:
			data, err := json.Marshal(e.Raw)
			if err != nil {
				continue
			}
			fmt.Fprintf(w, "event: %s\ndata: %s\n\n", e.Type, data)
			flusher.Flush()
		}
	}
}
