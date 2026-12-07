package main

import (
	"context"
	"fmt"
	"strings"

	"github.com/gotd/td/telegram"
	"github.com/gotd/td/tg"
)

// CreateChannelOptions 描述建频道参数。
type CreateChannelOptions struct {
	Title    string
	About    string
	Public   bool
	Username string
}

// CreatedChannel 是创建结果。
type CreatedChannel struct {
	ID         int64
	Title      string
	AccessHash int64
	Username   string
	InviteLink string
	IsPublic   bool
}

// createChannel 创建广播频道，并返回邀请链接。
func createChannel(ctx context.Context, client *telegram.Client, opts CreateChannelOptions) (*CreatedChannel, error) {
	api := client.API()

	title := strings.TrimSpace(opts.Title)
	if title == "" {
		return nil, fmt.Errorf("频道标题不能为空")
	}
	if opts.Public && strings.TrimSpace(opts.Username) == "" {
		return nil, fmt.Errorf("创建公开频道必须提供 username")
	}

	// 1. 默认创建私有广播频道（Broadcast=true）；私有频道才是"仅凭邀请链接加入"的语义。
	req := &tg.ChannelsCreateChannelRequest{
		Title:     title,
		About:     strings.TrimSpace(opts.About),
		Broadcast: true,
		Megagroup: false,
	}

	updates, err := api.ChannelsCreateChannel(ctx, req)
	if err != nil {
		return nil, fmt.Errorf("创建频道失败：%w", explainTelegramError(err))
	}
	chats, err := extractChats(updates)
	if err != nil {
		return nil, err
	}

	result := &CreatedChannel{Title: title, IsPublic: opts.Public}
	var channel *tg.Channel
	for _, chat := range chats {
		if ch, ok := chat.(*tg.Channel); ok {
			channel = ch
			result.ID = ch.ID
			result.AccessHash = ch.AccessHash
			result.Title = ch.GetTitle()
			break
		}
	}
	if channel == nil {
		return nil, fmt.Errorf("频道已创建，但未能从返回结果中解析出频道信息")
	}

	if opts.Public {
		if err := setChannelUsername(ctx, api, channel, opts.Username); err != nil {
			return result, err
		}
		result.Username = strings.TrimPrefix(strings.TrimSpace(opts.Username), "@")
	}

	link, err := exportInviteLink(ctx, api, channel)
	if err != nil {
		return result, fmt.Errorf("频道已创建，但生成邀请链接失败：%w", err)
	}
	result.InviteLink = link

	return result, nil
}

// extractChats 从 UpdatesClass 中取出聊天列表。
func extractChats(updates tg.UpdatesClass) ([]tg.ChatClass, error) {
	switch u := updates.(type) {
	case *tg.Updates:
		return u.Chats, nil
	case *tg.UpdatesCombined:
		return u.Chats, nil
	default:
		return nil, fmt.Errorf("服务端返回了非预期的更新类型：%T，请重试", updates)
	}
}

// setChannelUsername 为频道设置公开用户名。
func setChannelUsername(ctx context.Context, api *tg.Client, channel *tg.Channel, username string) error {
	input := &tg.InputChannel{
		ChannelID:  channel.ID,
		AccessHash: channel.AccessHash,
	}
	_, err := api.ChannelsUpdateUsername(ctx, &tg.ChannelsUpdateUsernameRequest{
		Channel:  input,
		Username: strings.TrimPrefix(strings.TrimSpace(username), "@"),
	})
	if err != nil {
		return fmt.Errorf("设置频道用户名失败：%w", explainTelegramError(err))
	}
	return nil
}

// exportInviteLink 导出频道邀请链接。
func exportInviteLink(ctx context.Context, api *tg.Client, channel *tg.Channel) (string, error) {
	peer := &tg.InputPeerChannel{
		ChannelID:  channel.ID,
		AccessHash: channel.AccessHash,
	}

	// 1. 先读取已有链接，避免每次调用都新建一条邀请。
	existing, err := api.MessagesGetExportedChatInvites(ctx, &tg.MessagesGetExportedChatInvitesRequest{
		Peer:    peer,
		AdminID: &tg.InputUserSelf{},
		Limit:   1,
		Revoked: false,
	})
	if err == nil && existing != nil {
		if len(existing.Invites) > 0 {
			if link := inviteLinkOf(existing.Invites[0]); link != "" {
				return link, nil
			}
		}
	}

	invite, err := api.MessagesExportChatInvite(ctx, &tg.MessagesExportChatInviteRequest{
		Peer: peer,
	})
	if err != nil {
		return "", explainTelegramError(err)
	}
	if link := inviteLinkOf(invite); link != "" {
		return link, nil
	}
	return "", fmt.Errorf("服务端未返回邀请链接")
}

// inviteLinkOf 从 ExportedChatInviteClass 中取链接文本。
func inviteLinkOf(invite tg.ExportedChatInviteClass) string {
	if exported, ok := invite.(*tg.ChatInviteExported); ok {
		return exported.Link
	}
	return ""
}
