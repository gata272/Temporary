import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 解析結果モデル

struct InspectionCheck: Identifiable, Sendable {
    enum Level: Sendable { case ok, warn, info }
    let id = UUID()
    let level: Level
    let title: String
    let detail: String
}

struct InspectionReport: Sendable {
    var fileName: String = ""
    var archiveSize: Int = 0
    var entryCount: Int = 0
    var totalUncompressed: Int = 0
    var isIPA: Bool = false
    var appName: String? = nil
    var displayName: String? = nil
    var bundleID: String? = nil
    var version: String? = nil
    var build: String? = nil
    var minimumOS: String? = nil
    var privacyKeys: [String] = []
    var extensionNames: [String] = []
    var largestFiles: [(name: String, size: Int)] = []
    var extensionBreakdown: [(ext: String, size: Int, count: Int)] = []
    var checks: [InspectionCheck] = []
}

// MARK: - 解析ロジック（バックグラウンド実行）

enum Inspector {
    static func analyze(fileName: String, data: Data) throws -> InspectionReport {
        let zip = try ZipArchive(data: data)
        let files = zip.entries.filter { !$0.isDirectory }
        var report = InspectionReport()
        report.fileName = fileName
        report.archiveSize = data.count
        report.entryCount = files.count
        report.totalUncompressed = files.reduce(0) { $0 + $1.uncompressedSize }

        // Payload/<App>.app/Info.plist を探す
        let infoPlist = files
            .filter { $0.name.hasPrefix("Payload/") && $0.name.hasSuffix(".app/Info.plist") }
            .sorted { $0.name.count < $1.name.count }
            .first
        report.isIPA = infoPlist != nil

        if let infoPlist {
            let components = infoPlist.name.split(separator: "/")
            if components.count >= 2 { report.appName = String(components[1]) }
            if let plistData = try? zip.extract(infoPlist, from: data),
               let object = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
               let dict = object as? [String: Any] {
                report.displayName = (dict["CFBundleDisplayName"] as? String)
                    ?? (dict["CFBundleName"] as? String)
                report.bundleID = dict["CFBundleIdentifier"] as? String
                report.version = dict["CFBundleShortVersionString"] as? String
                report.build = dict["CFBundleVersion"] as? String
                report.minimumOS = dict["MinimumOSVersion"] as? String
                report.privacyKeys = dict.keys
                    .filter { $0.hasPrefix("NS") && $0.hasSuffix("UsageDescription") }
                    .sorted()
            }
        }

        // 拡張（.appex）
        var appex = Set<String>()
        for entry in files {
            for part in entry.name.split(separator: "/") where part.hasSuffix(".appex") {
                appex.insert(String(part))
            }
        }
        report.extensionNames = appex.sorted()

        // サイズ内訳
        report.largestFiles = files
            .sorted { $0.uncompressedSize > $1.uncompressedSize }
            .prefix(8)
            .map { (name: $0.name, size: $0.uncompressedSize) }
        var byExt: [String: (size: Int, count: Int)] = [:]
        for entry in files {
            let ext = entry.pathExtension.isEmpty ? "(なし)" : entry.pathExtension
            var current = byExt[ext] ?? (0, 0)
            current.size += entry.uncompressedSize
            current.count += 1
            byExt[ext] = current
        }
        report.extensionBreakdown = byExt
            .map { (ext: $0.key, size: $0.value.size, count: $0.value.count) }
            .sorted { $0.size > $1.size }
            .prefix(8)
            .map { $0 }

        report.checks = makeChecks(zip: zip, files: files, data: data, report: report)
        return report
    }

    private static func makeChecks(zip: ZipArchive, files: [ZipEntry],
                                   data: Data, report: InspectionReport) -> [InspectionCheck] {
        var checks: [InspectionCheck] = []

        // 構造
        if report.isIPA {
            checks.append(.init(level: .ok, title: "IPA構造",
                                detail: "Payload/\(report.appName ?? "?") を確認しました"))
        } else if files.contains(where: { $0.name.contains(".xcodeproj/") }) {
            checks.append(.init(level: .info, title: "プロジェクトZIP",
                                detail: ".xcodeproj を含むため、ソース一式として検査しました"))
        } else {
            checks.append(.init(level: .info, title: "通常のZIP",
                                detail: "Payload/…app/Info.plist がないため、IPAとしては扱いません"))
        }

        // .appex 混入（LiveContainerでは拡張が登録されない）
        if report.extensionNames.isEmpty {
            checks.append(.init(level: .ok, title: "アプリ拡張（.appex）",
                                detail: "含まれていません"))
        } else {
            checks.append(.init(level: .warn, title: "アプリ拡張（.appex）が \(report.extensionNames.count) 件",
                                detail: report.extensionNames.joined(separator: ", ")
                                    + " — LiveContainerではウィジェット等の拡張は登録されません"))
        }

        // アイコン
        let hasIconFile = files.contains {
            $0.fileName.lowercased().contains("appicon") && $0.pathExtension == "png"
        }
        if report.isIPA {
            checks.append(hasIconFile
                ? .init(level: .ok, title: "アプリアイコン", detail: "アイコン画像を確認しました")
                : .init(level: .warn, title: "アプリアイコンが見当たりません",
                        detail: "LiveContainerで空白アイコンになる可能性があります"))
        }

        // ゴミファイル
        let junk = files.filter {
            $0.fileName == ".DS_Store" || $0.fileName == "Thumbs.db"
                || $0.name.contains("__MACOSX/") || $0.name.contains("/.git/")
                || $0.name.hasPrefix(".git/")
        }
        if junk.isEmpty {
            checks.append(.init(level: .ok, title: "ゴミファイル", detail: ".DS_Store等はありません"))
        } else {
            checks.append(.init(level: .warn, title: "ゴミファイルが \(junk.count) 件",
                                detail: junk.prefix(5).map(\.name).joined(separator: ", ")))
        }

        // ドットファイル（GHUploader / iOS Files 対策の確認）
        let hasWorkflow = files.contains { $0.name.contains(".github/workflows/") }
        if hasWorkflow {
            checks.append(.init(level: .ok, title: ".github/workflows",
                                detail: "Actionsのworkflowが含まれています"))
            // workflowのschemeと .xcscheme の照合
            let schemeNames = files
                .filter { $0.pathExtension == "xcscheme" }
                .map { ($0.fileName as NSString).deletingPathExtension }
            var workflowSchemes: [String] = []
            for entry in files where entry.name.contains(".github/workflows/")
                && (entry.pathExtension == "yml" || entry.pathExtension == "yaml")
                && entry.uncompressedSize < 200_000 {
                if let text = extractText(zip, entry, data) {
                    workflowSchemes += matches(of: #"-scheme\s+([A-Za-z0-9_\-]+)"#, in: text)
                }
            }
            for scheme in Set(workflowSchemes) where !schemeNames.isEmpty && !schemeNames.contains(scheme) {
                checks.append(.init(level: .warn, title: "scheme名の不一致の疑い",
                                    detail: "workflowは「\(scheme)」を指定していますが、.xcscheme は \(schemeNames.joined(separator: ", ")) です"))
            }
        }

        // 秘密情報パターン（値は表示しない）
        let secretHits = scanSecrets(zip: zip, files: files, data: data)
        if secretHits.isEmpty {
            checks.append(.init(level: .ok, title: "秘密情報のパターン",
                                detail: "トークン・鍵らしい文字列は見つかりませんでした"))
        } else {
            for hit in secretHits.prefix(10) {
                checks.append(.init(level: .warn, title: "秘密情報の疑い: \(hit.label)",
                                    detail: hit.file + "（値は表示していません）"))
            }
        }

        // プライバシーキー
        if !report.privacyKeys.isEmpty {
            checks.append(.init(level: .info, title: "プライバシー説明キー \(report.privacyKeys.count) 件",
                                detail: report.privacyKeys.joined(separator: ", ")))
        }

        return checks
    }

    private static func extractText(_ zip: ZipArchive, _ entry: ZipEntry, _ data: Data) -> String? {
        guard let raw = try? zip.extract(entry, from: data) else { return nil }
        return String(data: raw, encoding: .utf8)
    }

    private static func matches(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1,
                  let r = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private struct SecretHit { let label: String; let file: String }

    private static func scanSecrets(zip: ZipArchive, files: [ZipEntry], data: Data) -> [SecretHit] {
        let patterns: [(label: String, regex: String)] = [
            ("GitHubトークン", #"gh[pousr]_[A-Za-z0-9]{20,}"#),
            ("GitHub fine-grained PAT", #"github_pat_[A-Za-z0-9_]{20,}"#),
            ("AWSアクセスキー", #"AKIA[0-9A-Z]{16}"#),
            ("秘密鍵", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
            ("Slackトークン", #"xox[baprs]-[A-Za-z0-9\-]{10,}"#),
            ("APIキー代入", #"(?i)(api[_-]?key|secret|password)\s*[:=]\s*["'][^"']{8,}["']"#),
        ]
        let textExtensions: Set<String> = ["plist", "json", "txt", "swift", "yml", "yaml",
                                           "xml", "entitlements", "pbxproj", "md", "sh", "js", "ts"]
        var hits: [SecretHit] = []
        for entry in files where entry.uncompressedSize > 0 && entry.uncompressedSize < 2_000_000
            && textExtensions.contains(entry.pathExtension) {
            guard let text = extractText(zip, entry, data) else { continue }
            for pattern in patterns
            where text.range(of: pattern.regex, options: .regularExpression) != nil {
                hits.append(SecretHit(label: pattern.label, file: entry.name))
            }
            if hits.count >= 20 { break }
        }
        return hits
    }
}

// MARK: - 画面

struct InspectorView: View {
    /// 判定の絞り込み（Web版と同じ3段階）。
    enum CheckFilter: String, CaseIterable, Identifiable {
        case all = "すべて"
        case attention = "注意・情報"
        case warnOnly = "要修正だけ"
        var id: String { rawValue }

        func includes(_ level: InspectionCheck.Level) -> Bool {
            switch self {
            case .all: return true
            case .attention: return level != .ok
            case .warnOnly: return level == .warn
            }
        }
    }

    @State private var showingImporter = false
    @State private var isAnalyzing = false
    @State private var report: InspectionReport? = nil
    @State private var errorMessage: String? = nil
    @State private var checkFilter: CheckFilter = .all
    @State private var summaryCopied = false

    var body: some View {
        NavigationStack {
            Group {
                if let report {
                    reportList(report)
                } else {
                    emptyState
                }
            }
            .navigationTitle("出荷前検査")
            .toolbar {
                if let report {
                    ToolbarItem(placement: .secondaryAction) {
                        Button {
                            copySummary(report)
                        } label: {
                            Label(summaryCopied ? "コピーしました" : "要約をコピー",
                                  systemImage: summaryCopied ? "checkmark" : "doc.on.doc")
                        }
                        .disabled(isAnalyzing)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingImporter = true
                    } label: {
                        Label("IPA / ZIPを選ぶ", systemImage: "folder")
                    }
                    .disabled(isAnalyzing)
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.zip, UTType(filenameExtension: "ipa") ?? .data]
            ) { result in
                switch result {
                case .success(let url):
                    analyze(url: url)
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .alert("読み込めませんでした", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("閉じる", role: .cancel) {}
            } message: {
                Text((errorMessage ?? "")
                    + "\nIPA / ZIPファイルか確かめて、もう一度選んでください。")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.spaceM) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text("IPAやプロジェクトZIPを\n出荷前に検査します")
                .multilineTextAlignment(.center)
                .font(.headline)
            Text(".appexの混入、空白アイコン、ゴミファイル、\n秘密情報のパターン、サイズ内訳を確認します。\nファイルは端末の外へ送られません。")
                .multilineTextAlignment(.center)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                showingImporter = true
            } label: {
                Label("IPA / ZIPを選ぶ", systemImage: "folder")
                    .padding(.horizontal, Theme.spaceM)
                    .frame(minHeight: 44)
            }
            .primaryButton()
            .disabled(isAnalyzing)
            if isAnalyzing {
                ProgressView("ファイルを解析中…")
            }
        }
        .padding(Theme.spaceL)
        .frame(maxWidth: 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.pageBackground)
    }

    private func reportList(_ report: InspectionReport) -> some View {
        List {
            Section {
                verdictRow(report)
                InfoRow(label: "ファイル", value: report.fileName)
                InfoRow(label: "アーカイブサイズ", value: Format.bytes(report.archiveSize))
                InfoRow(label: "ファイル数", value: "\(report.entryCount)")
                InfoRow(label: "展開後サイズ", value: Format.bytes(report.totalUncompressed))
            } header: {
                Text("概要")
            }

            if report.isIPA {
                Section {
                    if let v = report.displayName { InfoRow(label: "表示名", value: v) }
                    if let v = report.bundleID { InfoRow(label: "Bundle ID", value: v) }
                    if let v = report.version {
                        InfoRow(label: "バージョン", value: report.build.map { "\(v) (\($0))" } ?? v)
                    }
                    if let v = report.minimumOS { InfoRow(label: "最低iOS", value: v) }
                } header: {
                    Text("Info.plist")
                }
            }

            Section {
                Picker("判定の絞り込み", selection: $checkFilter) {
                    ForEach(CheckFilter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                .listRowSeparator(.hidden)

                let visibleChecks = report.checks.filter { checkFilter.includes($0.level) }
                if visibleChecks.isEmpty {
                    Text("この絞り込みでは表示する判定がありません。「すべて」に戻すと全判定が見えます。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(visibleChecks) { check in
                        HStack(alignment: .top, spacing: Theme.spaceM) {
                            Image(systemName: iconName(for: check.level))
                                .foregroundStyle(iconColor(for: check.level))
                                .font(.body)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(check.title)
                                    .font(.subheadline.weight(.medium))
                                    .monospacedDigit()
                                Text(check.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text("判定")
            }

            if !report.extensionBreakdown.isEmpty {
                Section {
                    ForEach(report.extensionBreakdown, id: \.ext) { item in
                        InfoRow(label: ".\(item.ext)（\(item.count)件）",
                                value: Format.bytes(item.size))
                    }
                } header: {
                    Text("拡張子別のサイズ")
                }
            }

            if !report.largestFiles.isEmpty {
                Section {
                    ForEach(report.largestFiles, id: \.name) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name)
                                .font(.caption)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Text(Format.bytes(item.size))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("大きいファイル")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.pageBackground)
        .overlay {
            if isAnalyzing {
                ProgressView("ファイルを解析中…")
                    .padding(Theme.spaceL)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    /// 概要の先頭に置く結論。要修正の件数だけを大きく出す。
    private func verdictRow(_ report: InspectionReport) -> some View {
        let warnCount = report.checks.filter { $0.level == .warn }.count
        return HStack(spacing: Theme.spaceM) {
            Image(systemName: warnCount > 0
                  ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(warnCount > 0 ? Theme.accent : Color.secondary)
                .accessibilityHidden(true)
            Text(warnCount > 0 ? "要修正 \(warnCount)件" : "要修正はありません")
                .font(.headline)
                .monospacedDigit()
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    /// 検査結果の要約をコピーする（秘密情報の値は含めない）。
    private func copySummary(_ report: InspectionReport) {
        UIPasteboard.general.string = summaryText(report)
        summaryCopied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            summaryCopied = false
        }
    }

    private func summaryText(_ report: InspectionReport) -> String {
        var lines: [String] = []
        lines.append("出荷前検査: \(report.fileName)")
        lines.append("アーカイブ \(Format.bytes(report.archiveSize)) / "
                     + "\(report.entryCount)ファイル / 展開後 \(Format.bytes(report.totalUncompressed))")
        if let displayName = report.displayName {
            lines.append("表示名: \(displayName)")
        }
        if let bundleID = report.bundleID {
            lines.append("Bundle ID: \(bundleID)")
        }
        if let version = report.version {
            lines.append("バージョン: " + (report.build.map { "\(version) (\($0))" } ?? version))
        }
        let warnCount = report.checks.filter { $0.level == .warn }.count
        lines.append(warnCount > 0 ? "要修正 \(warnCount)件" : "要修正はありません")
        for check in report.checks where check.level != .ok {
            let mark = check.level == .warn ? "要修正" : "情報"
            lines.append("[\(mark)] \(check.title) — \(check.detail)")
        }
        return lines.joined(separator: "\n")
    }

    private func iconName(for level: InspectionCheck.Level) -> String {
        switch level {
        case .ok: return "checkmark.circle.fill"
        case .warn: return "exclamationmark.triangle.fill"
        case .info: return "info.circle"
        }
    }

    private func iconColor(for level: InspectionCheck.Level) -> Color {
        switch level {
        case .ok: return .secondary
        case .warn: return Theme.accent
        case .info: return .secondary
        }
    }

    private func analyze(url: URL) {
        isAnalyzing = true
        let name = url.lastPathComponent
        Task {
            do {
                let data = try readScopedData(url)
                let result = try await Task.detached(priority: .userInitiated) {
                    try Inspector.analyze(fileName: name, data: data)
                }.value
                report = result
                checkFilter = .all
                summaryCopied = false
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
            isAnalyzing = false
        }
    }
}
