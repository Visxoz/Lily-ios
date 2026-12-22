import SwiftUI
import YTMCore
import YTMPlayback

struct JamPeople: View {
    let jam: Jam
    let ask: (JamQuestion) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if jam.isHost, !jam.pending.isEmpty {
            requests
        }
        if !jam.members.isEmpty || !jam.away.isEmpty {
            HStack(spacing: 9) {
                JamHeading(title: "Listening together")
                Text(verbatim: jam.members.count.formatted())
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textSecondary)
                    .frame(minWidth: 23, minHeight: 23)
                    .background(theme.hover, in: Circle())
            }
            .accessibilityElement(children: .combine)
            .padding(.top, jam.pending.isEmpty ? 27 : 18)
            .padding(.bottom, 8)
            ForEach(jam.members, id: \.slot) { member in
                person(member, away: false)
            }
            ForEach(jam.away, id: \.slot) { member in
                person(member, away: true)
            }
        }
    }

    private func person(_ member: JamMember, away: Bool) -> some View {
        HStack(spacing: 13) {
            JamAvatar(name: member.name, slot: member.slot)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(verbatim: member.name).fontWeight(.medium).lineLimit(2)
                    if member.slot == jam.localSlot {
                        Text("(you)").foregroundStyle(theme.textSecondary).layoutPriority(1)
                    }
                }
                if away {
                    Text("Reconnecting…").font(.subheadline).foregroundStyle(theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
            if member.slot == 0 {
                HStack(spacing: 5) {
                    IconView(icon: .crown, size: 17, colour: theme.accent)
                    Text("Host").font(.subheadline.weight(.medium)).foregroundStyle(theme.accent)
                }
                .layoutPriority(1)
            } else if jam.isHost {
                JamMemberMenu(member: member) { ask(.remove(member)) }
                    .disabled(jam.status != .connected)
            }
        }
        .frame(minHeight: jam.pending.isEmpty ? 58 : 52)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var requests: some View {
        JamHeading(title: jam.pending.count == 1 ? "Join request" : "Join requests")
            .padding(.top, 18)
            .padding(.bottom, 10)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(jam.pending, id: \.slot) { member in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 13) {
                        JamAvatar(name: member.name, slot: member.slot)
                        Text(verbatim: member.name).fontWeight(.medium).lineLimit(2)
                    }
                    Text("Names aren’t verified. Only approve people you recognise.")
                        .font(.subheadline)
                        .foregroundStyle(theme.textSecondary)
                    JamActions(secondary: "Deny", primary: "Approve", enabled: !jam.locked) {
                        app.player.decideJamRequest(member.slot, approve: false)
                    } perform: {
                        app.player.decideJamRequest(member.slot, approve: true)
                    }
                    .disabled(jam.status != .connected)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 12)
                .background(theme.highlight, in: .rect(cornerRadius: 20))
                .accessibilityElement(children: .contain)
            }
        }
        Button { ask(.lock) } label: {
            Text("Deny all and lock Jam")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(theme.error)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(jam.status != .connected)
    }
}

private struct JamMemberMenu: View {
    let member: JamMember
    let remove: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        Menu {
            Button("Remove from Jam", role: .destructive, action: remove)
        } label: {
            IconView(icon: .more, size: 23, colour: theme.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel("More options")
        .accessibilityValue(Text(verbatim: member.name))
    }
}

struct JamHeading: View {
    let title: LocalizedStringResource

    var body: some View {
        Text(plain: title)
            .font(.title3.bold())
            .tracking(-0.42)
            .accessibilityAddTraits(.isHeader)
    }
}

struct JamAvatar: View {
    let name: String
    let slot: UInt8
    var size: CGFloat = 42
    @Environment(\.theme) private var theme

    var body: some View {
        let colour = theme.jamColour(slot: slot)
        Text(verbatim: name.prefix(1).uppercased())
            .font(.system(size: size * 0.43, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .foregroundStyle(colour)
            .frame(width: size, height: size)
            .background(colour.opacity(0.18), in: Circle())
            .overlay { Circle().strokeBorder(colour.opacity(0.2)) }
            .clipShape(Circle())
            .accessibilityHidden(true)
    }
}
