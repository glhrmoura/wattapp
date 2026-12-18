package main

import (
	"os"
	"strings"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/appstate"
	"go.mau.fi/whatsmeow/types"
)

func (b *bridge) pairPhone(cmd command) {
	phone := strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, cmd.Text)
	if len(phone) < 10 {
		b.emit(outEvent{"type": "error", "message": "pair_phone: número inválido"})
		return
	}
	code, err := b.client.PairPhone(b.ctx, phone, true, whatsmeow.PairClientChrome, "Chrome (Mac OS)")
	if err != nil {
		b.fail("pair_phone", err)
		return
	}
	b.emit(outEvent{"type": "pair_code", "code": code})
}

func (b *bridge) setOwnName(cmd command) {
	name := strings.TrimSpace(cmd.Text)
	if name == "" {
		return
	}
	if err := b.client.SendAppState(b.ctx, appstate.BuildSettingPushName(name)); err != nil {
		b.fail("profile_edit", err)
		return
	}
	b.client.Store.PushName = name
	_ = b.client.Store.Save(b.ctx)
	b.emitConnected()
}

func (b *bridge) setOwnAbout(cmd command) {
	text := strings.TrimSpace(cmd.Text)
	if err := b.client.SetStatusMessage(b.ctx, types.SetStatusInput{Text: &text}); err != nil {
		b.fail("profile_edit", err)
		return
	}
	if id := b.client.Store.ID; id != nil {
		b.emitProfile(id.ToNonAD().String())
	}
}

func (b *bridge) setOwnPhoto(cmd command) {
	id := b.client.Store.ID
	if id == nil {
		return
	}
	data, err := os.ReadFile(cmd.Path)
	if err == nil {
		_, err = b.client.SetGroupPhoto(b.ctx, id.ToNonAD(), data)
	}
	if err != nil {
		b.fail("profile_edit", err)
		return
	}
	go b.fetchAvatar(b.canonical(id.ToNonAD()), "")
}

func (b *bridge) emitFullPrivacy(settings types.PrivacySettings) {
	b.emitPrivacy(settings)
	b.emit(outEvent{"type": "privacy_all", "mentions": map[string]string{
		"last":         string(settings.LastSeen),
		"online":       string(settings.Online),
		"profile":      string(settings.Profile),
		"status":       string(settings.Status),
		"groupadd":     string(settings.GroupAdd),
		"readreceipts": string(settings.ReadReceipts),
	}})
}

func (b *bridge) privacy(cmd command) {
	if cmd.Kind == "" {
		settings, err := b.client.TryFetchPrivacySettings(b.ctx, true)
		if err != nil {
			b.fail("privacy", err)
			return
		}
		b.emitFullPrivacy(*settings)
		return
	}
	settings, err := b.client.SetPrivacySetting(b.ctx, types.PrivacySettingType(cmd.Kind), types.PrivacySetting(cmd.Text))
	if err != nil {
		b.fail("privacy", err)
		return
	}
	b.emitFullPrivacy(settings)
}
