package main

import (
	"fmt"
	"hash/fnv"
	"os"
	"strings"
	"time"

	"go.mau.fi/whatsmeow"
	"go.mau.fi/whatsmeow/types"
	"go.mau.fi/whatsmeow/types/events"
)

func (b *bridge) actorName(jid types.JID) string {
	member := b.canonical(jid)
	if member.User == b.selfUser || (b.client.Store.LID.User != "" && jid.User == b.client.Store.LID.User) {
		return "Você"
	}
	return strings.TrimPrefix(b.memberName(member, ""), "~")
}

func (b *bridge) actorOf(sender, senderPN *types.JID) (types.JID, string) {
	if senderPN != nil && !senderPN.IsEmpty() {
		return *senderPN, b.actorName(*senderPN)
	}
	if sender != nil && !sender.IsEmpty() {
		return *sender, b.actorName(*sender)
	}
	return types.EmptyJID, ""
}

func (b *bridge) nameList(jids []types.JID) string {
	list := make([]string, 0, len(jids))
	for _, jid := range jids {
		list = append(list, b.actorName(jid))
	}
	if len(list) <= 1 {
		return strings.Join(list, "")
	}
	return strings.Join(list[:len(list)-1], ", ") + " e " + list[len(list)-1]
}

func (b *bridge) emitSystem(chat types.JID, at time.Time, text string) {
	if at.IsZero() {
		at = time.Now()
	}
	h := fnv.New32a()
	h.Write([]byte(text))
	b.emit(outEvent{
		"type":      "message",
		"chat":      chat.String(),
		"id":        fmt.Sprintf("sys-%d-%x", at.Unix(), h.Sum32()),
		"sender":    "",
		"fromMe":    false,
		"isGroup":   chat.Server == types.GroupServer,
		"text":      text,
		"timestamp": at.Unix(),
		"history":   true,
		"system":    true,
	})
}

func withActor(actor, text string) string {
	if actor == "" {
		return strings.ToUpper(text[:1]) + text[1:]
	}
	return actor + " " + text
}

func (b *bridge) handleGroupInfo(evt *events.GroupInfo) {
	chat := b.canonical(evt.JID)
	if ignored(chat) {
		return
	}
	b.groupSizes.Delete(evt.JID.String())
	actorJID, actor := b.actorOf(evt.Sender, evt.SenderPN)
	at := evt.Timestamp
	if evt.Name != nil {
		b.names.Store(chat.String(), true)
		b.emit(outEvent{"type": "chat", "jid": chat.String(), "name": evt.Name.Name, "isGroup": true})
		b.emitSystem(chat, at, withActor(actor, fmt.Sprintf("mudou o nome do grupo para \"%s\"", evt.Name.Name)))
	}
	if evt.Topic != nil {
		if evt.Topic.TopicDeleted || evt.Topic.Topic == "" {
			b.emitSystem(chat, at, withActor(actor, "apagou a descrição do grupo"))
		} else {
			b.emitSystem(chat, at, withActor(actor, "mudou a descrição do grupo"))
		}
	}
	if evt.Announce != nil {
		if evt.Announce.IsAnnounce {
			b.emitSystem(chat, at, withActor(actor, "alterou as configurações para que somente admins possam enviar mensagens"))
		} else {
			b.emitSystem(chat, at, withActor(actor, "alterou as configurações para que todos os membros possam enviar mensagens"))
		}
	}
	if evt.Locked != nil {
		if evt.Locked.IsLocked {
			b.emitSystem(chat, at, withActor(actor, "alterou as configurações para que somente admins possam editar os dados do grupo"))
		} else {
			b.emitSystem(chat, at, withActor(actor, "alterou as configurações para que todos os membros possam editar os dados do grupo"))
		}
	}
	if evt.Ephemeral != nil {
		timer := uint32(0)
		if evt.Ephemeral.IsEphemeral {
			timer = evt.Ephemeral.DisappearingTimer
		}
		b.emitSystem(chat, at, ephemeralText(timer))
		b.emit(outEvent{"type": "ephemeral", "chat": chat.String(), "seconds": timer})
	}
	if len(evt.Join) > 0 {
		switch {
		case evt.JoinReason == "invite":
			b.emitSystem(chat, at, b.nameList(evt.Join)+" entrou usando o link de convite")
		case actor == "" || (len(evt.Join) == 1 && b.canonical(evt.Join[0]).User == b.canonical(actorJID).User):
			b.emitSystem(chat, at, b.nameList(evt.Join)+" entrou")
		default:
			b.emitSystem(chat, at, actor+" adicionou "+b.nameList(evt.Join))
		}
	}
	if len(evt.Leave) > 0 {
		if actor == "" || (len(evt.Leave) == 1 && b.canonical(evt.Leave[0]).User == b.canonical(actorJID).User) {
			b.emitSystem(chat, at, b.nameList(evt.Leave)+" saiu")
		} else {
			b.emitSystem(chat, at, actor+" removeu "+b.nameList(evt.Leave))
		}
	}
	for _, jid := range evt.Promote {
		b.emitSystem(chat, at, b.actorName(jid)+" agora é admin")
	}
	for _, jid := range evt.Demote {
		b.emitSystem(chat, at, b.actorName(jid)+" não é mais admin")
	}
	if evt.Delete != nil {
		b.emitSystem(chat, at, "Este grupo foi apagado")
	}
	go b.emitProfile(evt.JID.String())
	go b.emitMembers(evt.JID.String())
}

func (b *bridge) handleJoinedGroup(evt *events.JoinedGroup) {
	chat := b.canonical(evt.JID)
	if ignored(chat) {
		return
	}
	b.names.Store(chat.String(), true)
	b.emit(outEvent{"type": "chat", "jid": chat.String(), "name": evt.Name, "isGroup": true})
	at := evt.GroupCreated
	if at.IsZero() {
		at = time.Now()
	}
	_, actor := b.actorOf(evt.Sender, evt.SenderPN)
	switch {
	case evt.Type == "new" && (actor == "Você" || actor == ""):
		b.emitSystem(chat, at, fmt.Sprintf("Você criou o grupo \"%s\"", evt.Name))
	case evt.Type == "new":
		b.emitSystem(chat, at, fmt.Sprintf("%s criou o grupo \"%s\" e adicionou você", actor, evt.Name))
	case evt.Reason == "invite":
		b.emitSystem(chat, at, "Você entrou usando o link de convite")
	case actor != "":
		b.emitSystem(chat, at, actor+" adicionou você")
	default:
		b.emitSystem(chat, at, "Você foi adicionado ao grupo")
	}
	go b.fetchAvatar(chat, "")
}

func (b *bridge) groupJID(cmd command) (types.JID, bool) {
	jid, err := types.ParseJID(cmd.Chat)
	if err != nil || jid.Server != types.GroupServer {
		b.emit(outEvent{"type": "error", "message": "group: grupo inválido"})
		return jid, false
	}
	return jid, true
}

func (b *bridge) parseJIDs(ids []string) []types.JID {
	out := []types.JID{}
	for _, raw := range ids {
		if jid, err := types.ParseJID(raw); err == nil && jid.User != "" {
			out = append(out, jid)
		}
	}
	return out
}

func (b *bridge) createGroup(cmd command) {
	name := strings.TrimSpace(cmd.Text)
	if name == "" {
		return
	}
	info, err := b.client.CreateGroup(b.ctx, whatsmeow.ReqCreateGroup{Name: name, Participants: b.parseJIDs(cmd.IDs)})
	if err != nil {
		b.fail("group", err)
		return
	}
	chat := b.canonical(info.JID)
	b.names.Store(chat.String(), true)
	b.emit(outEvent{"type": "chat", "jid": chat.String(), "name": info.Name, "isGroup": true})
	b.emitSystem(chat, time.Now(), fmt.Sprintf("Você criou o grupo \"%s\"", info.Name))
	b.emit(outEvent{"type": "group_created", "jid": chat.String(), "name": info.Name})
}

func (b *bridge) updateGroup(cmd command) {
	jid, ok := b.groupJID(cmd)
	if !ok {
		return
	}
	var err error
	switch cmd.Cmd {
	case "group_name":
		err = b.client.SetGroupName(b.ctx, jid, strings.TrimSpace(cmd.Text))
	case "group_topic":
		err = b.client.SetGroupTopic(b.ctx, jid, "", "", strings.TrimSpace(cmd.Text))
	case "group_setting":
		if cmd.Kind == "announce" {
			err = b.client.SetGroupAnnounce(b.ctx, jid, cmd.Value)
		} else {
			err = b.client.SetGroupLocked(b.ctx, jid, cmd.Value)
		}
	case "group_leave":
		err = b.client.LeaveGroup(b.ctx, jid)
	case "group_photo":
		var data []byte
		data, err = os.ReadFile(cmd.Path)
		if err == nil {
			_, err = b.client.SetGroupPhoto(b.ctx, jid, data)
		}
	case "group_members":
		action := map[string]whatsmeow.ParticipantChange{
			"add": whatsmeow.ParticipantChangeAdd, "remove": whatsmeow.ParticipantChangeRemove,
			"promote": whatsmeow.ParticipantChangePromote, "demote": whatsmeow.ParticipantChangeDemote,
		}[cmd.Kind]
		var result []types.GroupParticipant
		result, err = b.client.UpdateGroupParticipants(b.ctx, jid, b.parseJIDs(cmd.IDs), action)
		failed := []types.JID{}
		for _, p := range result {
			if p.Error != 0 {
				failed = append(failed, p.JID)
			}
		}
		if err == nil && len(failed) > 0 {
			b.emit(outEvent{"type": "error", "message": "group_members: " + b.nameList(failed)})
		}
	}
	if err != nil {
		b.fail("group", err)
	}
	b.groupSizes.Delete(jid.String())
	b.emitProfile(cmd.Chat)
}

func (b *bridge) groupInvite(cmd command) {
	jid, ok := b.groupJID(cmd)
	if !ok {
		return
	}
	link, err := b.client.GetGroupInviteLink(b.ctx, jid, cmd.Value)
	if err != nil {
		b.fail("group_invite", err)
		return
	}
	b.emit(outEvent{"type": "invite", "jid": b.canonical(jid).String(), "text": link})
}

func inviteCode(text string) string {
	text = strings.TrimSpace(text)
	if i := strings.LastIndex(text, "/"); i >= 0 {
		text = text[i+1:]
	}
	return strings.TrimSpace(strings.SplitN(text, "?", 2)[0])
}

func (b *bridge) joinGroup(cmd command) {
	jid, err := b.client.JoinGroupWithLink(b.ctx, inviteCode(cmd.Text))
	if err != nil {
		b.fail("group_join", err)
		return
	}
	chat := b.canonical(jid)
	b.resolveName(chat, "")
	b.emit(outEvent{"type": "group_created", "jid": chat.String()})
}
