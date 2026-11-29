import Foundation

/// A well-known model vendor, so adding it only takes its key — a copy of the
/// desktop's `src/lib/provider-presets.ts` (codeg 0.50.1). The server keeps
/// `presetId` as an opaque string and the desktop looks the preset up by it
/// to label a provider, so the ids must stay the desktop's. Names aren't
/// translated; a vendor with separate China and global platforms has one
/// preset for each (`region`).
struct ProviderPreset: Identifiable, Hashable, Sendable {
    enum Region: String, Sendable { case cn, global }

    let id: String
    let name: String
    var region: Region?
    let endpoints: [ProviderEndpoint]
    /// Where the vendor hands out API keys.
    let keysUrl: String

    init(id: String, name: String, region: Region? = nil, endpoints: [ProviderEndpoint], keysUrl: String) {
        self.id = id
        self.name = name
        self.region = region
        self.endpoints = endpoints
        self.keysUrl = keysUrl
    }

    /// "Kimi (China)" / "Kimi（国内）"; the bare name without a region.
    var label: String {
        switch region {
        case .cn: String(localized: "\(name) (China)")
        case .global: String(localized: "\(name) (Global)")
        case nil: name
        }
    }

    static func find(_ id: String?) -> ProviderPreset? {
        guard let id, !id.isEmpty else { return nil }
        return all.first { $0.id == id }
    }

    /// The desktop's `PROVIDER_PRESETS`, in its order.
    static let all: [ProviderPreset] = [
        ProviderPreset(id: "anthropic", name: "Anthropic", endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.anthropic.com"),
        ], keysUrl: "https://console.anthropic.com/settings/keys"),
        ProviderPreset(id: "openai", name: "OpenAI", endpoints: [
            ProviderEndpoint(protocol: .openaiResponses, baseUrl: "https://api.openai.com/v1"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.openai.com/v1"),
        ], keysUrl: "https://platform.openai.com/api-keys"),
        ProviderPreset(id: "gemini", name: "Google Gemini", endpoints: [
            ProviderEndpoint(protocol: .gemini, baseUrl: "https://generativelanguage.googleapis.com"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://generativelanguage.googleapis.com/v1beta/openai"),
        ], keysUrl: "https://aistudio.google.com/apikey"),
        ProviderPreset(id: "deepseek", name: "DeepSeek", endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.deepseek.com/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.deepseek.com/v1"),
        ], keysUrl: "https://platform.deepseek.com/api_keys"),
        ProviderPreset(id: "moonshot-cn", name: "Kimi", region: .cn, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.moonshot.cn/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.moonshot.cn/v1"),
        ], keysUrl: "https://platform.moonshot.cn/console/api-keys"),
        ProviderPreset(id: "moonshot", name: "Kimi", region: .global, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.moonshot.ai/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.moonshot.ai/v1"),
        ], keysUrl: "https://platform.moonshot.ai/console/api-keys"),
        ProviderPreset(id: "zhipu", name: "Zhipu GLM", region: .cn, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://open.bigmodel.cn/api/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://open.bigmodel.cn/api/paas/v4"),
        ], keysUrl: "https://open.bigmodel.cn/usercenter/proj-mgmt/apikeys"),
        ProviderPreset(id: "zai", name: "Z.ai", region: .global, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.z.ai/api/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.z.ai/api/paas/v4"),
        ], keysUrl: "https://z.ai/manage-apikey/apikey-list"),
        ProviderPreset(id: "bailian", name: "Alibaba Bailian (Qwen)", region: .cn, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://dashscope.aliyuncs.com/apps/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ], keysUrl: "https://bailian.console.aliyun.com/?tab=model#/api-key"),
        ProviderPreset(id: "qwen", name: "Alibaba Model Studio (Qwen)", region: .global, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://dashscope-intl.aliyuncs.com/apps/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"),
        ], keysUrl: "https://modelstudio.console.alibabacloud.com/?tab=playground#/api-key"),
        ProviderPreset(id: "minimax-cn", name: "MiniMax", region: .cn, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.minimaxi.com/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.minimaxi.com/v1"),
        ], keysUrl: "https://platform.minimaxi.com/user-center/basic-information/interface-key"),
        ProviderPreset(id: "minimax", name: "MiniMax", region: .global, endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://api.minimax.io/anthropic"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.minimax.io/v1"),
        ], keysUrl: "https://platform.minimax.io/user-center/basic-information/interface-key"),
        ProviderPreset(id: "openrouter", name: "OpenRouter", endpoints: [
            ProviderEndpoint(protocol: .anthropicMessages, baseUrl: "https://openrouter.ai/api"),
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://openrouter.ai/api/v1"),
        ], keysUrl: "https://openrouter.ai/keys"),
        ProviderPreset(id: "siliconflow-cn", name: "SiliconFlow", region: .cn, endpoints: [
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.siliconflow.cn/v1"),
        ], keysUrl: "https://cloud.siliconflow.cn/account/ak"),
        ProviderPreset(id: "siliconflow", name: "SiliconFlow", region: .global, endpoints: [
            ProviderEndpoint(protocol: .openaiChat, baseUrl: "https://api.siliconflow.com/v1"),
        ], keysUrl: "https://cloud.siliconflow.com/account/ak"),
    ]
}
