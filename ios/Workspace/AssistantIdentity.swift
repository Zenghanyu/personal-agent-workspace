import SwiftUI

enum AssistantIdentity {
    static let key = "workspace.assistantName"
    static let original = "Link"
    static let limit = 16

    static func validName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...limit).contains(name.count), name.utf8.count <= 256,
              name.rangeOfCharacter(from: .newlines) == nil,
              name.unicodeScalars.allSatisfy({ !$0.properties.isBidiControl && $0.properties.generalCategory != .control }),
              name.unicodeScalars.contains(where: { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint })
        else { return nil }
        return name
    }

    static func greeting(at date: Date = .now, calendar: Calendar = .current) -> String {
        switch calendar.component(.hour, from: date) {
        case 5...10: "早上好"
        case 11...13: "中午好"
        case 14...17: "下午好"
        case 18...23: "晚上好"
        default: "你好"
        }
    }
}

struct AssistantNameEditor: View {
    @AppStorage(AssistantIdentity.key) private var savedName = ""
    @State private var name = ""
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss
    private var valid: String? { AssistantIdentity.validName(name) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(.workspaceLogo).resizable().scaledToFit()
                        .frame(width: 72, height: 72).padding(-8).accessibilityHidden(true)
                    Text(savedName.isEmpty ? "以后怎么叫我？" : "给我换个名字")
                        .font(.title.bold())
                    HStack {
                        TextField(AssistantIdentity.original, text: $name)
                            .focused($editing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.go).onSubmit(save)
                            .accessibilityIdentifier("assistantName")
                        Text("\(name.count)/\(AssistantIdentity.limit)").font(.caption.monospacedDigit())
                            .foregroundStyle(valid == nil && !name.isEmpty ? Color.red : Color.secondary)
                    }.padding(16).background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 15))
                    Button(action: save) {
                        Text(valid.map { "就叫 \($0)" } ?? "确认名字")
                            .fontWeight(.semibold).frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(valid == nil).accessibilityIdentifier("saveAssistantName")
                    if !savedName.isEmpty && savedName != AssistantIdentity.original {
                        Button("恢复默认名字 \(AssistantIdentity.original)") {
                            savedName = AssistantIdentity.original
                            dismiss()
                        }.frame(maxWidth: .infinity)
                    }
                }.padding(.horizontal, 24).padding(.vertical, 14)
            }
            .chatCanvas($editing)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .onAppear {
                name = savedName
                editing = true
            }
        }
    }

    private func save() {
        guard let valid else { return }
        savedName = valid
        dismiss()
    }
}

struct LinkWelcome: View {
    let savedName: String
    let paired: Bool
    let rename: () -> Void
    let pair: () -> Void
    @Environment(\.verticalSizeClass) private var height

    var body: some View {
        VStack(spacing: 16) {
            Image(.workspaceLogo).resizable().scaledToFit()
                .frame(width: 120, height: 120)
                .background {
                    RadialGradient(colors: [Color.accentColor.opacity(0.10), .clear],
                                   center: .center, startRadius: 32, endRadius: 142)
                        .frame(width: 284, height: 284)
                }
                .accessibilityHidden(true)
            Text("你好，我是 " + (savedName.isEmpty ? AssistantIdentity.original : savedName))
                .font(.largeTitle.bold()).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("firstGreeting")
            if !paired {
                Button(action: pair) {
                    Label("连接第一台设备", systemImage: "qrcode.viewfinder")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 38)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                    .padding(.top, 24).accessibilityIdentifier("startPairing")
            }
            Button(savedName.isEmpty ? "给我起名" : "修改名字", action: rename)
                .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                .accessibilityIdentifier("nameAssistant")
            if paired && savedName.isEmpty {
                Button("就叫 Link") { UserDefaults.standard.set(AssistantIdentity.original, forKey: AssistantIdentity.key) }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        }
        .frame(maxWidth: 320).frame(maxWidth: .infinity)
        .padding(.top, height == .compact ? 8 : 76)
    }
}

/// Show onboarding on demand when an existing pairing restores a conversation.
struct LinkIntroduction: View {
    @AppStorage(AssistantIdentity.key) private var savedName = ""
    @State private var editing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LinkWelcome(savedName: savedName, paired: true, rename: { editing = true }, pair: {})
                    .padding(.horizontal, 20)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("关闭") { dismiss() } }
            .sheet(isPresented: $editing, onDismiss: {
                if !savedName.isEmpty { dismiss() }
            }) { AssistantNameEditor() }
            .onChange(of: savedName) {
                if !editing && !savedName.isEmpty { dismiss() }
            }
        }
    }
}
