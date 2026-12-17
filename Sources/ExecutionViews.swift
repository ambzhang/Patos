import SwiftUI

struct ExecutionStepView: View {
    let entry: ExecutionEntry
    var showsTime = true
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background

    var body: some View {
        let palette = PatosPalette(dark: scheme == .dark, background: background)
        let accent = entry.state == .warning ? palette.amber : entry.state == .success ? palette.green : palette.blue
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: entry.state == .warning ? "exclamationmark.circle"
                      : entry.state == .success ? "checkmark.circle" : "circle.dotted")
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text(entry.title).fontWeight(.semibold).foregroundStyle(accent)
                if showsTime {
                    Spacer(minLength: 4)
                    Text(entry.date, style: .time).monospacedDigit().foregroundStyle(palette.muted)
                }
            }
            Text(entry.agent).foregroundStyle(palette.muted)
            if let detail = entry.detail, !detail.isEmpty {
                Text(detail).foregroundStyle(palette.bodyInk).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
    }
}

private struct ExecutionStepsPage: View {
    let entries: [ExecutionEntry]
    @State private var anchor: UUID?

    var body: some View {
        let range = ExecutionPage.range(entries, anchor: anchor)
        VStack(alignment: .leading, spacing: 10) {
            if entries.count > ExecutionPage.size {
                HStack(spacing: 8) {
                    Button("较早") { anchor = entries[max(0, range.lowerBound - ExecutionPage.size)].id }
                        .disabled(range.lowerBound == 0)
                    Text("\(range.lowerBound + 1)–\(range.upperBound) / \(entries.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button("较新") {
                        let next = range.upperBound
                        anchor = next >= entries.count - ExecutionPage.size ? nil : entries[next].id
                    }.disabled(range.upperBound == entries.count)
                    Spacer(minLength: 0)
                    if anchor != nil { Button("回到最新") { anchor = nil } }
                }.buttonStyle(.borderless).font(.caption)
            }
            ForEach(entries[range]) { ExecutionStepView(entry: $0) }
        }
    }
}

struct InlineExecutionGroup: View {
    let entries: [ExecutionEntry]
    let running: Bool
    @Binding var expanded: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background

    var body: some View {
        let palette = PatosPalette(dark: scheme == .dark, background: background)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "list.bullet")
                    Text("执行过程").fontWeight(.semibold)
                    Text("\(entries.count) 步").foregroundStyle(palette.muted).monospacedDigit()
                    Spacer(minLength: 4)
                    if running { ProgressView().controlSize(.mini) }
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption2.weight(.semibold))
                }
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("执行过程，\(entries.count) 步")
            .accessibilityValue(expanded ? "已展开" : "已折叠")
            if expanded {
                Divider().padding(.horizontal, 10)
                ExecutionStepsPage(entries: entries)
                .padding(12)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .background { PatosGlassSurface(palette: palette, radius: 11) }
    }
}


struct InspectorExecutionTurn: View {
    let group: ExecutionTurnGroup
    let running: Bool
    @Binding var expanded: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.patosBackground) private var background

    var body: some View {
        let palette = PatosPalette(dark: scheme == .dark, background: background)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: group.prompt == nil ? "clock" : "text.bubble")
                            .foregroundStyle(running ? palette.blue : palette.muted)
                            .accessibilityHidden(true)
                        Text(group.title)
                            .font(.callout.weight(.semibold))
                            .lineLimit(expanded ? nil : 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.muted)
                            .accessibilityHidden(true)
                    }
                    HStack(spacing: 8) {
                        if let date = group.date { Text(date, format: .dateTime.month().day().hour().minute()) }
                        Text("\(group.entries.count) 步")
                        if running {
                            ProgressView().controlSize(.mini)
                            Text("执行中").foregroundStyle(palette.blue)
                        }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(palette.muted)
                }
                .padding(11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(group.title)
            .accessibilityValue("执行过程，\(group.entries.count) 步，" + (expanded ? "已展开" : "已折叠"))
            if expanded {
                Divider().padding(.horizontal, 11)
                ExecutionStepsPage(entries: group.entries)
                .padding(11)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { PatosGlassSurface(palette: palette, radius: 10) }
        .overlay { if running { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.accent.opacity(0.7)) } }
    }
}
