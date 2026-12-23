// Permission computation, per Discord's documented algorithm
// (developers/topics/permissions "Permission Overwrites"):
//   base:    @everyone | each of the member's roles; owner or ADMINISTRATOR = all
//   channel: base, then @everyone overwrite, then the member's role overwrites
//            (allows and denies OR-ed together), then the member overwrite.
// Threads use their parent channel's overwrites. Without VIEW_CHANNEL a member
// implicitly has no permissions in the channel.

PERM_CREATE_INSTANT_INVITE :: (cast(u64) 1) << 0;
PERM_KICK_MEMBERS :: (cast(u64) 1) << 1;
PERM_BAN_MEMBERS :: (cast(u64) 1) << 2;
PERM_ADMINISTRATOR :: (cast(u64) 1) << 3;
PERM_VIEW_AUDIT_LOG :: (cast(u64) 1) << 7;
PERM_VIEW_GUILD_ANALYTICS :: (cast(u64) 1) << 19;
PERM_MANAGE_WEBHOOKS :: (cast(u64) 1) << 29;
PERM_MODERATE_MEMBERS :: (cast(u64) 1) << 40;
PERM_MANAGE_CHANNELS :: (cast(u64) 1) << 4;
PERM_MANAGE_GUILD :: (cast(u64) 1) << 5;
PERM_ADD_REACTIONS :: (cast(u64) 1) << 6;
PERM_VIEW_CHANNEL :: (cast(u64) 1) << 10;
PERM_SEND_MESSAGES :: (cast(u64) 1) << 11;
PERM_MANAGE_MESSAGES :: (cast(u64) 1) << 13;
PERM_ATTACH_FILES :: (cast(u64) 1) << 15;
PERM_READ_MESSAGE_HISTORY :: (cast(u64) 1) << 16;
PERM_MENTION_EVERYONE :: (cast(u64) 1) << 17;
PERM_USE_EXTERNAL_EMOJIS :: (cast(u64) 1) << 18;
PERM_USE_EXTERNAL_STICKERS :: (cast(u64) 1) << 37;
PERM_CONNECT :: (cast(u64) 1) << 20;
PERM_CHANGE_NICKNAME :: (cast(u64) 1) << 26;
PERM_MANAGE_NICKNAMES :: (cast(u64) 1) << 27;
PERM_SPEAK :: (cast(u64) 1) << 21;
PERM_MUTE_MEMBERS :: (cast(u64) 1) << 22;
PERM_DEAFEN_MEMBERS :: (cast(u64) 1) << 23;
PERM_MOVE_MEMBERS :: (cast(u64) 1) << 24;
PERM_USE_SOUNDBOARD :: (cast(u64) 1) << 42;
PERM_USE_EXTERNAL_SOUNDS :: (cast(u64) 1) << 45;
PERM_MANAGE_ROLES :: (cast(u64) 1) << 28;
PERM_MANAGE_GUILD_EXPRESSIONS :: (cast(u64) 1) << 30;
PERM_REQUEST_TO_SPEAK :: (cast(u64) 1) << 32;
PERM_MANAGE_EVENTS :: (cast(u64) 1) << 33;
PERM_MANAGE_THREADS :: (cast(u64) 1) << 34;
PERM_CREATE_PUBLIC_THREADS :: (cast(u64) 1) << 35;
PERM_SEND_MESSAGES_IN_THREADS :: (cast(u64) 1) << 38;
PERM_CREATE_GUILD_EXPRESSIONS :: (cast(u64) 1) << 43;
PERM_CREATE_EVENTS :: (cast(u64) 1) << 44;
PERM_SEND_VOICE_MESSAGES :: (cast(u64) 1) << 46;
PERM_SEND_POLLS :: (cast(u64) 1) << 49;
PERM_PIN_MESSAGES :: (cast(u64) 1) << 51;

PERM_ALL :: U64_MAX;

// compute_base_permissions: guild-level permissions of user_id holding member_roles.
compute_base_permissions :: (g: *Guild, user_id: Snowflake, member_roles: []Snowflake) -> u64 {
	if !g return 0;
	if g.owner_id != 0 && g.owner_id == user_id return PERM_ALL;
	perms: u64;
	for r: g.roles {
		if r.id == g.id {
			perms |= r.permissions; // @everyone shares the guild's id
			continue;
		}
		if array_find(member_roles, r.id) perms |= r.permissions;
	}
	return ifx (perms & PERM_ADMINISTRATOR) then PERM_ALL else perms;
}

// compute_overwrites applies a channel's overwrites to base permissions.
compute_overwrites :: (base: u64, guild_id: Snowflake, user_id: Snowflake, member_roles: []Snowflake, overwrites: []Overwrite) -> u64 {
	if base & PERM_ADMINISTRATOR return PERM_ALL;
	perms := base;
	for o: overwrites {
		if o.kind == 0 && o.id == guild_id {
			perms = (perms & ~o.deny) | o.allow;
			break;
		}
	}
	allow, deny: u64;
	for o: overwrites {
		if o.kind == 0 && o.id != guild_id && array_find(member_roles, o.id) {
			allow |= o.allow;
			deny |= o.deny;
		}
	}
	perms &= ~deny;
	perms |= allow;
	for o: overwrites {
		if o.kind == 1 && o.id == user_id {
			perms = (perms & ~o.deny) | o.allow;
			break;
		}
	}
	return ifx (perms & PERM_VIEW_CHANNEL) then perms else 0;
}

// Our role ids in a guild: the READY / member-update side table, else the Store's member.
my_roles :: (s: *Store, guild_id: Snowflake) -> []Snowflake {
	r := my_guild_roles(s, guild_id);
	if r.data return r; // the side table knows (even "no roles")
	m := member_get(s, guild_id, s.me);
	if m return m.roles;
	return .[];
}

// guild_permissions: our guild-level permissions.
guild_permissions :: (s: *Store, guild_id: Snowflake) -> u64 {
	return compute_base_permissions(guild_get(s, guild_id), s.me, my_roles(s, guild_id));
}

// channel_permissions: our permissions in a guild channel (threads: their parent's).
// DMs and unknown channels give 0.
channel_permissions :: (s: *Store, channel_id: Snowflake) -> u64 {
	ch := channel_get(s, channel_id);
	if !ch || ch.guild_id == 0 return 0;
	return channel_permissions_of(s, channel_id, s.me, my_roles(s, ch.guild_id));
}

// channel_permissions_of: user_id's permissions in a channel, given their role ids.
channel_permissions_of :: (s: *Store, channel_id: Snowflake, user_id: Snowflake, roles: []Snowflake) -> u64 {
	ch := channel_get(s, channel_id);
	if !ch || ch.guild_id == 0 return 0;
	if is_thread(ch) && ch.parent_id {
		p := channel_get(s, ch.parent_id);
		if p ch = p;
	}
	g := guild_get(s, ch.guild_id);
	if !g return 0;
	base := compute_base_permissions(g, user_id, roles);
	perms := compute_overwrites(base, g.id, user_id, roles, ch.overwrites);
	// a timed-out member keeps only View Channel and Read Message History (not the owner or an admin)
	if timed_out(s, g.id, user_id) && g.owner_id != user_id && !(base & PERM_ADMINISTRATOR) perms &= PERM_VIEW_CHANNEL | PERM_READ_MESSAGE_HISTORY;
	return perms;
}

// timed_out: when user_id's timeout in the guild ends (unix ms), 0 when they aren't timed out.
timed_out :: (s: *Store, guild_id: Snowflake, user_id: Snowflake) -> s64 {
	m := member_get(s, guild_id, user_id);
	return ifx m && m.timeout_until_ms > now_ms() then m.timeout_until_ms else 0;
}

// can_set_nickname: may we change user_id's server nickname? Our own needs
// CHANGE_NICKNAME (or MANAGE_NICKNAMES); someone else's needs MANAGE_NICKNAMES and,
// unless we own the guild, a highest role above theirs (the owner's can't be changed).
can_set_nickname :: (s: *Store, guild_id: Snowflake, user_id: Snowflake) -> bool {
	g := guild_get(s, guild_id);
	if !g return false;
	perms := guild_permissions(s, guild_id);
	if user_id == s.me return has_permission(perms, PERM_CHANGE_NICKNAME) || has_permission(perms, PERM_MANAGE_NICKNAMES);
	if !has_permission(perms, PERM_MANAGE_NICKNAMES) return false;
	return outranks(s, g, user_id);
}

// can_moderate: may we kick (PERM_KICK_MEMBERS) or ban (PERM_BAN_MEMBERS) user_id? Never ourselves or the
// owner; otherwise the permission and, unless we own the guild, a highest role above theirs.
can_moderate :: (s: *Store, guild_id: Snowflake, user_id: Snowflake, perm: u64) -> bool {
	g := guild_get(s, guild_id);
	if !g || user_id == s.me || !has_permission(guild_permissions(s, guild_id), perm) return false;
	return outranks(s, g, user_id);
}

// outranks: we own g, or our highest role sits above user_id's (who isn't the owner).
outranks :: (s: *Store, g: *Guild, user_id: Snowflake) -> bool {
	guild_id := g.id;
	if g.owner_id == s.me return true;
	if g.owner_id == user_id return false;
	highest :: (g: *Guild, roles: []Snowflake) -> int {
		top := 0;
		for g.roles if it.position > top && array_find(roles, it.id) top = it.position;
		return top;
	}
	m := member_get(s, guild_id, user_id);
	theirs: []Snowflake;
	if m theirs = m.roles;
	return highest(g, my_roles(s, guild_id)) > highest(g, theirs);
}

// can_pin_message: the message menu's Pin / Unpin (canPinMessage): a user message
// (MessageTypeSets.USER_MESSAGE), in a DM / group DM or with PIN_MESSAGES and
// READ_MESSAGE_HISTORY, not in a voice or stage channel, not a failed send.
can_pin_message :: (s: *Store, m: *Message) -> bool {
	ch := channel_get(s, m.channel_id);
	if !ch || m.failed || m.pending || ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice return false;
	user_message := false;
	for int.[0, 19, 20, 23, 26, 41, 45, 47, 68] if m.kind == it user_message = true;
	return user_message && (ch.guild_id == 0 || has_permission(channel_permissions(s, ch.id), PERM_PIN_MESSAGES | PERM_READ_MESSAGE_HISTORY));
}

// has_permission: every bit of `want` is set.
// computeMemberListId: "everyone" when @everyone may view the channel (a thread: its parent) and no
// overwrite denies it, else the murmurhash3 (seed 0) of its VIEW_CHANNEL overwrites as "allow:<id>" and
// "deny:<id>", sorted and joined by "," (temp).
member_list_id :: (s: *Store, ch: *Channel) -> string {
	if is_thread(ch) && ch.kind != .Private_Thread ch = channel_get(s, ch.parent_id);
	if !ch return "everyone";
	g := guild_get(s, ch.guild_id);
	everyone := false;
	if g for g.roles if it.id == g.id everyone = (it.permissions & PERM_VIEW_CHANNEL) != 0;
	parts: [..]string;
	parts.allocator = temp;
	for ch.overwrites {
		if it.deny & PERM_VIEW_CHANNEL everyone = false;
		if it.allow & PERM_VIEW_CHANNEL array_add(*parts, tprint("allow:%", it.id));
		else if it.deny & PERM_VIEW_CHANNEL array_add(*parts, tprint("deny:%", it.id));
	}
	if everyone && ch.kind != .Private_Thread return "everyone";
	quick_sort(parts, compare_strings);
	return tprint("%", murmur3_32(join(..parts, ",",, temp)));
}

has_permission :: (perms: u64, want: u64) -> bool { return (perms & want) == want; }

// channel_private: the lock on a channel's icon. @everyone can't see it (a voice or stage channel: can't
// join it); a private thread always. A server whose roles haven't arrived has none.
channel_private :: (s: *Store, ch: *Channel) -> bool {
	if ch.kind == .Private_Thread return true;
	if is_thread(ch) || ch.guild_id == 0 return false;
	g := guild_get(s, ch.guild_id);
	if !g || !g.roles.count return false;
	perms: u64;
	for g.roles if it.id == g.id { perms = it.permissions; break; }
	if perms & PERM_ADMINISTRATOR return false;
	for ch.overwrites if it.kind == 0 && it.id == g.id { perms = (perms & ~it.deny) | it.allow; break; }
	need := PERM_VIEW_CHANNEL;
	if ch.kind == .Guild_Voice || ch.kind == .Guild_Stage_Voice need |= PERM_CONNECT;
	return !has_permission(perms, need);
}

