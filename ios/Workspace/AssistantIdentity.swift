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

struct FirstGreeting: View {
    let rename: () -> Void
    @AppStorage(AssistantIdentity.key) private var savedName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("你好，我是 \(AssistantIdentity.original)")
                .font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("firstGreeting")
            Text("我能接续电脑上的会话，需要你确认时会提醒你。你想怎么称呼我？")
                .foregroundStyle(.secondary).lineSpacing(4)
            HStack(spacing: 12) {
                Button("给我起名", action: rename).buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("nameAssistant")
                Button("就叫 \(AssistantIdentity.original)") { savedName = AssistantIdentity.original }
                    .buttonStyle(.bordered)
            }
            .buttonBorderShape(.capsule).controlSize(.large)
            .font(.subheadline.weight(.medium)).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    Text("名字保存在这台设备上，以后轻点对话顶部的名字就能修改。")
                        .font(.footnote).foregroundStyle(.secondary)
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
    @State private var expanded: String?
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(.workspaceLogo).resizable().scaledToFit().frame(width: 88, height: 88)
                .padding(-12).accessibilityHidden(true)
            if savedName.isEmpty {
                FirstGreeting(rename: rename)
            } else {
                Text("\(AssistantIdentity.greeting())，我是 \(savedName)")
                    .font(.title.bold()).fixedSize(horizontal: false, vertical: true)
            }
            Text("我能帮你做什么").font(.headline).padding(.top, 8)
            VStack(spacing: 0) {
                feature("terminal", "接着电脑上的工作", "继续刚才的代码会话",
                        "在「动态」里打开「会话」，选中已授权的项目，接下来发的消息就会回到那台电脑。")
                Divider().padding(.leading, 52)
                feature("hand.raised", "等你确认时提醒你", "看清设备和项目，再授权或回答",
                        "有请求时，对话上方会显示待办。点开核对操作，可以允许一次、拒绝，或直接回答问题。")
                Divider().padding(.leading, 52)
                feature("tray.and.arrow.down", "把成果带回手机", "预览、保存或转发文件",
                        "在「工作台」选择设备，打开「成果文件」。下载并校验后，就能预览或存到手机。")
            }
            if !paired {
                Button(action: pair) {
                    Label("连接第一台设备", systemImage: "qrcode.viewfinder")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 7)
                }.buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 16))
                    .accessibilityIdentifier("startPairing")
                Text("先扫描助手主机的配对码，再连接工作电脑。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 14).padding(.horizontal, 2)
    }

    private func feature(_ icon: String, _ title: String, _ subtitle: String, _ explanation: String) -> some View {
        let open = expanded == icon
        return Button {
            withAnimation(reduced ? nil : .easeInOut(duration: 0.18)) { expanded = open ? nil : icon }
        } label: {
            HStack(alignment: .top, spacing: 13) {
                Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(.indigo)
                    .frame(width: 38, height: 38).background(.indigo.opacity(0.09), in: .rect(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body.weight(.medium))
                    Text(open ? explanation : subtitle).font(.subheadline)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(3)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0)).padding(.top, 12)
            }.padding(.vertical, 12).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("intro.\(icon)")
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
