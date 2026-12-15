import AppKit

enum AntigravityPool: CaseIterable {
    case gemini, claudeGPT

    init?(groupName: String) {
        let name = groupName.lowercased()
        if name.contains("gemini") { self = .gemini }
        else if name.contains("claude") || name.contains("gpt") { self = .claudeGPT }
        else { return nil }
    }

    var title: String { self == .gemini ? "Gemini" : "Claude / GPT" }

    func group(in snapshot: AntigravityQuotaSnapshot?) -> AntigravityQuotaGroup? {
        snapshot?.groups.first { AntigravityPool(groupName: $0.name) == self }
    }
}

struct AntigravityQuotaPresentation {
    let state: AntigravityQuotaState?
    let isRefreshing: Bool

    static func formattedTierLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let stripped = trimmed.replacingOccurrences(of: "Google AI ", with: "", options: [.anchored, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, !["unknown", "unspecified", "none", "null", "n/a", "unavailable"]
            .contains(stripped.lowercased()) else { return nil }
        if stripped == stripped.lowercased() {
            return stripped.prefix(1).uppercased() + stripped.dropFirst()
        }
        return stripped
    }

    var subscriptionTierLabel: String? {
        guard let state, state.lastError == nil, state.status == .success || state.status == .stale else { return nil }
        return Self.formattedTierLabel(state.usableSnapshot?.subscriptionTier)
    }

    var emptyListMessage: String {
        if state?.lastError == .providerRestricted { return "服务商已限制此账号，自动请求已暂停。" }
        if state?.lastError == .rateLimited { return "服务商限流，冷却后可刷新。" }
        if state?.snapshot != nil { return "暂无模型额度" }
        if isRefreshing || state?.status == .loading { return "正在读取模型额度…" }
        switch state?.status ?? .idle {
        case .authenticationRequired: return "在 Antigravity CLI 中登录后刷新。"
        case .cliUnavailable:
            return state?.lastError == .unsupportedVersion
                ? "请升级 Antigravity CLI 至 \(AntigravityQuotaCLI.minimumVersionLabel)+ 后刷新。"
                : "安装 Antigravity CLI 后刷新。"
        case .failed, .stale: return "请稍后重试。"
        default: return "刷新后查看模型额度。"
        }
    }

    private static func formattedRefreshTime(_ date: Date) -> String {
        QuotaDisplayTime.updatedClockString(date)
    }

    var connectionStatus: (text: String, color: NSColor, help: String) {
        if state?.lastError == .rateLimited {
            let until = state?.retryAt.map { "冷却至 " + QuotaDisplayTime.formatter().string(from: $0) } ?? "请等待冷却结束"
            return ("服务商限流 · 冷却中", .systemOrange, until)
        }
        if state?.lastError == .providerRestricted {
            return ("服务商限制 · 自动请求已暂停", .systemOrange,
                    "服务商已限制此账号，自动额度刷新与定时唤醒已暂停。确认服务商解除限制后，可手动恢复检查。")
        }
        if state?.lastError == .protectionUnavailable {
            return ("保护状态不可用", .systemOrange, "无法读取或保存账号保护状态，额度请求已暂停。")
        }
        if state?.lastError == .accessDenied {
            return ("账号无访问权限", .systemOrange, "Google 拒绝了此账号的 Antigravity 额度查询。")
        }
        let fullFormatter = QuotaDisplayTime.formatter()
        let lastSync = state?.snapshot.map { "上次刷新 " + fullFormatter.string(from: $0.fetchedAt) }

        let problemText: String?
        switch state?.status ?? .idle {
        case .authenticationRequired:
            problemText = "CLI 未登录"
        case .cliUnavailable:
            problemText = state?.lastError == .unsupportedVersion ? "CLI 版本不支持" : "CLI 未安装"
        case .failed, .stale:
            if state?.lastError == .timedOut {
                problemText = "读取超时"
            } else if state?.lastError != nil {
                problemText = "读取失败"
            } else {
                problemText = nil
            }
        default:
            problemText = nil
        }

        if let problemText {
            let detail = state?.lastError == .unsupportedVersion
                ? "请升级 Antigravity CLI 至 \(AntigravityQuotaCLI.minimumVersionLabel)+"
                : problemText
            let help = [detail, lastSync].compactMap { $0 }.joined(separator: " · ")
            return (problemText, .systemOrange, help)
        }

        if let fetchedAt = state?.snapshot?.fetchedAt {
            let text = "上次更新 " + Self.formattedRefreshTime(fetchedAt)
            return (text, .secondaryLabelColor, lastSync ?? text)
        }

        if isRefreshing || state?.status == .loading {
            return ("正在刷新", .controlAccentColor, "正在刷新")
        }
        return ("等待刷新", .secondaryLabelColor, "等待刷新")
    }
}
