package main

import (
	"errors"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

type groupSizeEntry struct {
	size int
	at   time.Time
}

func backoff(attempt int) time.Duration {
	delay := time.Duration(1<<min(attempt, 6)) * time.Second
	return min(delay, time.Minute)
}

func (b *bridge) connectWithRetry() {
	if !b.reconnecting.TryLock() {
		return
	}
	defer b.reconnecting.Unlock()
	for attempt := 0; ; attempt++ {
		if b.client.Store.ID == nil {
			return
		}
		b.client.Disconnect()
		err := b.client.Connect()
		if err == nil {
			return
		}
		b.fail("connect", err)
		select {
		case <-b.ctx.Done():
			return
		case <-time.After(backoff(attempt)):
		}
	}
}

func (b *bridge) commandChatValid(cmd command) bool {
	if cmd.Chat == "" {
		return true
	}
	if _, err := types.ParseJID(cmd.Chat); err == nil {
		return true
	}
	if cmd.TempID != "" {
		b.emit(outEvent{"type": "send_failed", "tempId": cmd.TempID, "message": "Conversa inválida: " + cmd.Chat})
	}
	b.emit(outEvent{"type": "error", "message": cmd.Cmd + ": conversa inválida (" + cmd.Chat + ")"})
	return false
}

func (b *bridge) logout() {
	err := b.client.Logout(b.ctx)
	if err != nil && !errors.Is(err, whatsmeow.ErrNotLoggedIn) {
		b.fail("logout", err)
		return
	}
	b.emit(outEvent{"type": "logged_out"})
}

func (b *bridge) resolveAll(ids []string) {
	groups := map[string]*types.GroupInfo{}
	if list, err := b.client.GetJoinedGroups(b.ctx); err == nil {
		for _, info := range list {
			groups[info.JID.String()] = info
			b.groupSizes.Store(info.JID.String(), groupSizeEntry{size: max(len(info.Participants)-1, 1), at: time.Now()})
		}
	}
	for _, raw := range ids {
		jid, err := types.ParseJID(raw)
		if err != nil || ignored(jid) {
			continue
		}
		canonical := b.canonical(jid)
		if canonical != jid {
			b.emit(outEvent{"type": "merge", "chat": raw, "jid": canonical.String()})
		}
		b.names.Store(canonical.String(), true)
		if canonical.Server == types.GroupServer {
			if info, ok := groups[canonical.String()]; ok {
				b.emit(outEvent{"type": "chat", "jid": canonical.String(), "name": info.Name, "isGroup": true, "fallback": false})
			}
		} else {
			b.emitName(canonical, "")
		}
		b.emitSettings(canonical)
	}
}

func (b *bridge) deleteChatErr(cmd command) error {
	parsed, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return err
	}
	return b.client.SendAppState(b.ctx, appstate.BuildDeleteChat(b.altJID(parsed), time.Time{}, nil, true))
}

func (b *bridge) changeSettingErr(cmd command) error {
	parsed, err := types.ParseJID(cmd.Chat)
	if err != nil {
		return err
	}
	target := b.altJID(parsed)
	var patch appstate.PatchInfo
	switch cmd.Cmd {
	case "archive":
		patch = appstate.BuildArchive(target, cmd.Value, time.Time{}, nil)
	case "pin":
		patch = appstate.BuildPin(target, cmd.Value)
	case "mute":
		patch = appstate.BuildMute(target, cmd.Value, time.Duration(cmd.Duration)*time.Second)
	case "read":
		patch = appstate.BuildMarkChatAsRead(target, cmd.Value, time.Time{}, nil)
	default:
		return errors.New("unknown setting " + cmd.Cmd)
	}
	return b.client.SendAppState(b.ctx, patch)
}
