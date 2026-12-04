package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"time"
)

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type mcpTool struct {
	Name        string         `json:"name"`
	Title       string         `json:"title,omitempty"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
	Annotations map[string]any `json:"annotations,omitempty"`
	run         func(args map[string]any) (any, error)
}

const mcpInstructions = `WattApp headless: the user's own WhatsApp account, running locally on this Mac.
Wherever a tool takes "chat", pass a JID (5581999999999@s.whatsapp.net, 1203...@g.us), a phone number with country code, or a contact/group name; ambiguous names return the candidates.
Start with whatsapp_status. If it is not logged in, ask the user for their phone number and call whatsapp_pair_phone.
Typical flow: whatsapp_list_chats -> whatsapp_read_messages -> whatsapp_send_message. Message ids come from whatsapp_read_messages.
Media files are saved locally; their "path" can be opened with the Read tool.
Only send, edit, delete or react when the user asked for it, and show the exact text before sending anything on the user's behalf.`

func schema(required []string, props map[string]any) map[string]any {
	s := map[string]any{"type": "object", "properties": props}
	if len(required) > 0 {
		s["required"] = required
	}
	return s
}

func str(desc string) map[string]any { return map[string]any{"type": "string", "description": desc} }
func num(desc string) map[string]any { return map[string]any{"type": "integer", "description": desc} }
func boolean(desc string) map[string]any {
	return map[string]any{"type": "boolean", "description": desc}
}

func argString(args map[string]any, key string) string {
	if v, ok := args[key].(string); ok {
		return v
	}
	return ""
}

func argInt(args map[string]any, key string, fallback int) int {
	if v, ok := args[key].(float64); ok {
		return int(v)
	}
	return fallback
}

func argBool(args map[string]any, key string) *bool {
	if v, ok := args[key].(bool); ok {
		return &v
	}
	return nil
}

var readOnly = map[string]any{"readOnlyHint": true, "openWorldHint": true}
var writes = map[string]any{"readOnlyHint": false, "destructiveHint": false, "openWorldHint": true}
var destructive = map[string]any{"readOnlyHint": false, "destructiveHint": true, "openWorldHint": true}

func (h *headless) tools() []mcpTool {
	chat := str("JID, phone number with country code, or contact/group name")
	return []mcpTool{
		{Name: "whatsapp_status", Title: "Status", Description: "Connection and login state of the WhatsApp account (status, own JID and name, QR code while waiting for login).", InputSchema: schema(nil, map[string]any{}), Annotations: readOnly,
			run: func(map[string]any) (any, error) { return h.store.status(), nil }},
		{Name: "whatsapp_pair_phone", Title: "Link with phone number", Description: "Start linking this headless client to a WhatsApp account and return an 8-character pairing code the user types on their phone (Settings > Linked devices > Link a device > Link with phone number instead).", InputSchema: schema([]string{"phone"}, map[string]any{"phone": str("Phone number with country and area code, digits only, e.g. 5581999999999")}), Annotations: writes,
			run: func(a map[string]any) (any, error) { return h.pairPhone(argString(a, "phone")) }},
		{Name: "whatsapp_list_chats", Title: "List chats", Description: "List conversations, pinned first, then most recent. Includes unread count and last message preview.", InputSchema: schema(nil, map[string]any{
			"query":       str("Filter by name or JID"),
			"unread_only": boolean("Only chats with unread messages"),
			"archived":    map[string]any{"type": "string", "enum": []string{"exclude", "only", "all"}, "description": "Archived chats: exclude (default), only, all"},
			"limit":       num("Max chats, default 30"),
		}), Annotations: readOnly,
			run: func(a map[string]any) (any, error) {
				archived := argString(a, "archived")
				if archived == "" {
					archived = "exclude"
				}
				unread := argBool(a, "unread_only")
				return h.store.listChats(chatFilter{Query: argString(a, "query"), UnreadOnly: unread != nil && *unread, Archived: archived, Limit: argInt(a, "limit", 30)}), nil
			}},
		{Name: "whatsapp_read_messages", Title: "Read messages", Description: "Messages of one chat, oldest to newest. Use 'before' (unix seconds, the timestamp of the oldest message you have) to page back. Does not mark them as read.", InputSchema: schema([]string{"chat"}, map[string]any{
			"chat": chat, "limit": num("Max messages, default 30, max 500"), "before": num("Only messages older than this unix timestamp"),
		}), Annotations: readOnly,
			run: func(a map[string]any) (any, error) {
				jid, err := h.resolveChat(argString(a, "chat"))
				if err != nil {
					return nil, err
				}
				msgs, found := h.store.messages(jid, min(max(argInt(a, "limit", 30), 1), maxMessagesPerChat), int64(argInt(a, "before", 0)))
				if !found {
					msgs = []storedMessage{}
				}
				return map[string]any{"chat": jid, "messages": msgs}, nil
			}},
		{Name: "whatsapp_send_message", Title: "Send message", Description: "Send a text message. Optionally reply to (quote) a message id.", InputSchema: schema([]string{"chat", "text"}, map[string]any{
			"chat": chat, "text": str("Message text (WhatsApp formatting: *bold*, _italic_, ~strike~)"), "reply_to": str("Message id to quote"),
		}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return h.sendText(argString(a, "chat"), argString(a, "text"), argString(a, "reply_to"))
			}},
		{Name: "whatsapp_send_file", Title: "Send file", Description: "Send a local file: image, video, audio, voice note (OGG/Opus), sticker (WebP) or document. The kind is detected from the file when omitted.", InputSchema: schema([]string{"chat", "path"}, map[string]any{
			"chat": chat, "path": str("Absolute path of the local file"), "caption": str("Caption (image, video, document)"),
			"kind":     map[string]any{"type": "string", "enum": []string{"image", "video", "audio", "voice", "sticker", "document"}},
			"reply_to": str("Message id to quote"),
		}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return h.sendFile(argString(a, "chat"), argString(a, "path"), argString(a, "caption"), argString(a, "kind"), argString(a, "reply_to"))
			}},
		{Name: "whatsapp_react", Title: "React", Description: "React to a message with an emoji. An empty emoji removes your reaction.", InputSchema: schema([]string{"chat", "message_id", "emoji"}, map[string]any{
			"chat": chat, "message_id": str("Message id"), "emoji": str("A single emoji, or empty to remove"),
		}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return map[string]bool{"ok": true}, h.react(argString(a, "chat"), argString(a, "message_id"), argString(a, "emoji"))
			}},
		{Name: "whatsapp_edit_message", Title: "Edit message", Description: "Edit the text of one of your own recent messages.", InputSchema: schema([]string{"chat", "message_id", "text"}, map[string]any{
			"chat": chat, "message_id": str("Id of your message"), "text": str("New text"),
		}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return map[string]bool{"ok": true}, h.edit(argString(a, "chat"), argString(a, "message_id"), argString(a, "text"))
			}},
		{Name: "whatsapp_delete_message", Title: "Delete message for everyone", Description: "Delete one of your own messages for everyone.", InputSchema: schema([]string{"chat", "message_id"}, map[string]any{
			"chat": chat, "message_id": str("Id of your message"),
		}), Annotations: destructive,
			run: func(a map[string]any) (any, error) {
				return map[string]bool{"ok": true}, h.revoke(argString(a, "chat"), argString(a, "message_id"))
			}},
		{Name: "whatsapp_mark_read", Title: "Mark as read", Description: "Mark a chat as read (sends read receipts for its unread messages).", InputSchema: schema([]string{"chat"}, map[string]any{"chat": chat}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return map[string]bool{"ok": true}, h.markRead(argString(a, "chat"))
			}},
		{Name: "whatsapp_update_chat", Title: "Update chat", Description: "Archive, pin, mute, mark unread or block a chat. Only the fields you pass change.", InputSchema: schema([]string{"chat"}, map[string]any{
			"chat": chat, "archived": boolean("Archive or unarchive"), "pinned": boolean("Pin or unpin"), "muted": boolean("Mute or unmute"),
			"mute_seconds": num("Mute duration in seconds; omit to mute forever"), "marked_unread": boolean("Mark as unread"), "blocked": boolean("Block or unblock (contacts only)"),
		}), Annotations: writes,
			run: func(a map[string]any) (any, error) {
				return h.changeSettings(argString(a, "chat"), settingsChange{Archived: argBool(a, "archived"), Pinned: argBool(a, "pinned"), Muted: argBool(a, "muted"), MuteSeconds: int64(argInt(a, "mute_seconds", 0)), MarkedUnread: argBool(a, "marked_unread"), Blocked: argBool(a, "blocked")})
			}},
		{Name: "whatsapp_chat_info", Title: "Chat info", Description: "Profile of a contact (about, business name) or a group (description, owner, participants with admin flag).", InputSchema: schema([]string{"chat"}, map[string]any{"chat": chat}), Annotations: readOnly,
			run: func(a map[string]any) (any, error) { return h.chatInfo(argString(a, "chat")) }},
		{Name: "whatsapp_search_contacts", Title: "Search contacts", Description: "Search the address book by name or number. Use it to find a JID for someone with no chat yet.", InputSchema: schema(nil, map[string]any{
			"query": str("Name or number"), "limit": num("Max results, default 30"),
		}), Annotations: readOnly,
			run: func(a map[string]any) (any, error) {
				return h.contacts(argString(a, "query"), argInt(a, "limit", 30)), nil
			}},
		{Name: "whatsapp_wait_for_messages", Title: "Wait for new messages", Description: "Block until new incoming messages arrive (optionally from one chat) or the timeout ends; returns them. Useful to wait for a reply.", InputSchema: schema(nil, map[string]any{
			"chat": chat, "timeout_seconds": num("1 to 600, default 60"),
		}), Annotations: readOnly,
			run: func(a map[string]any) (any, error) {
				timeout := time.Duration(min(max(argInt(a, "timeout_seconds", 60), 1), 600)) * time.Second
				return h.waitForMessages(argString(a, "chat"), timeout)
			}},
	}
}

func (h *headless) serveMCP(w http.ResponseWriter, r *http.Request) {
	var req rpcRequest
	if err := decodeBody(r, &req); err != nil || req.Method == "" {
		writeJSON(w, 400, map[string]any{"jsonrpc": "2.0", "id": nil, "error": map[string]any{"code": -32700, "message": "parse error"}})
		return
	}
	if len(req.ID) == 0 {
		w.WriteHeader(http.StatusAccepted)
		return
	}
	result, rpcErr := h.handleRPC(req)
	resp := map[string]any{"jsonrpc": "2.0", "id": req.ID}
	if rpcErr != nil {
		resp["error"] = rpcErr
	} else {
		resp["result"] = result
	}
	writeJSON(w, 200, resp)
}

func (h *headless) handleRPC(req rpcRequest) (any, map[string]any) {
	switch req.Method {
	case "initialize":
		var params struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		json.Unmarshal(req.Params, &params)
		version := params.ProtocolVersion
		if version == "" {
			version = "2025-06-18"
		}
		return map[string]any{
			"protocolVersion": version,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "wattapp", "title": "WattApp (WhatsApp)", "version": "1.0.0"},
			"instructions":    mcpInstructions,
		}, nil
	case "ping":
		return map[string]any{}, nil
	case "tools/list":
		return map[string]any{"tools": h.tools()}, nil
	case "tools/call":
		var params struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &params); err != nil {
			return nil, map[string]any{"code": -32602, "message": "invalid params"}
		}
		for _, tool := range h.tools() {
			if tool.Name != params.Name {
				continue
			}
			if params.Arguments == nil {
				params.Arguments = map[string]any{}
			}
			out, err := tool.run(params.Arguments)
			return toolResult(out, err), nil
		}
		return nil, map[string]any{"code": -32602, "message": "unknown tool: " + params.Name}
	}
	return nil, map[string]any{"code": -32601, "message": "method not found: " + req.Method}
}

func toolResult(out any, err error) map[string]any {
	if err != nil {
		return map[string]any{"content": []map[string]any{{"type": "text", "text": err.Error()}}, "isError": true}
	}
	data, mErr := json.MarshalIndent(out, "", " ")
	if mErr != nil {
		return toolResult(nil, errors.New("could not encode result"))
	}
	return map[string]any{"content": []map[string]any{{"type": "text", "text": string(data)}}}
}
