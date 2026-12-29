import SwiftUI

extension SearchService.Provider {
    var label:String {
        switch self {
        case .exa: "Exa"
        case .openverse: "Openverse"
        case .brave: "Brave"
        case .serper: "Serper"
        case .tavily: "Tavily"
        }
    }
    var needsKey:Bool { self != .exa && self != .openverse }
    var account:String { "search." + rawValue }
    func supports(images:Bool) -> Bool { images ? self != .exa : self != .openverse }
}

extension SearchService {
    struct Configuration {
        let defaults:UserDefaults
        let credentials:LocalCredentials

        init(_ defaults:UserDefaults, credentials:LocalCredentials? = nil) {
            self.defaults = defaults
            self.credentials = credentials ?? SecretStore.serviceCredentials
        }
        func key(_ provider:Provider) throws -> String {
            guard provider.needsKey else { return "" }
            guard defaults.bool(forKey:provider.account+".enabled") else { throw PublicDataRequestIssue(reason:"Set a search key in Advanced settings. No query was sent.") }
            let value = try credentials.load(provider.account)
            guard !value.isEmpty else { throw PublicDataRequestIssue(reason:"Set a search key in Advanced settings. No query was sent.") }
            return value
        }
        func available(_ provider:Provider) -> Bool { (try? key(provider)) != nil }
        func selection(_ images:Bool) -> String { images ? "imageSearchProvider.v1":"webSearchProvider.v1" }
        func selected(_ images:Bool) -> Provider {
            guard let name = defaults.string(forKey:selection(images)), let choice = Provider(rawValue:name),
                  choice.supports(images:images) else { return images ? .openverse:.exa }
            return choice
        }
        func store(_ raw:String,for service:Provider) throws {
            let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            guard service.needsKey, value.utf8.count < 4096, value.rangeOfCharacter(from:.controlCharacters) == nil else { throw CocoaError(.fileWriteUnknown) }
            try credentials.save(value,account:service.account)
            defaults.set(!value.isEmpty,forKey:service.account+".enabled")
            for image in [false,true] where value.isEmpty && defaults.string(forKey:selection(image)) == service.rawValue {
                defaults.removeObject(forKey:selection(image))
            }
        }
    }

    static func scoped(_ tool:Row, defaults:UserDefaults) -> Row {
        guard var function = tool["function"] as? Row, function["name"] as? String == "search_public",
              var parameters = function["parameters"] as? Row, var props = parameters["properties"] as? Row else { return tool }
        let config = Configuration(defaults)
        let list = Provider.allCases.filter(config.available)
        props["provider"] = ["type":"string","enum":list.map(\.rawValue),
            "description":"Optional. Web: " + list.filter{$0.supports(images:false)}.map(\.rawValue).joined(separator:", ") +
            ". Images: " + list.filter{$0.supports(images:true)}.map(\.rawValue).joined(separator:", ") +
            ". Defaults: " + config.selected(false).rawValue + ", " + config.selected(true).rawValue]
        parameters["properties"] = props
        function["parameters"] = parameters
        var result = tool
        result["function"] = function
        return result
    }
}

struct ServiceSettings:View {
    typealias Provider = SearchService.Provider
    let model:AppModel
    @State private var key = ""
    @State private var service = Provider.brave
    #if FERRILA_JAMENDO
    @State private var jamendoID = ""
    #endif
    @State private var alias = ""
    @State private var address = ""
    @State private var notice = ""
    @State private var revision = 0
    private var config:SearchService.Configuration { .init(model.preferences) }

    var body:some View {
        let _ = revision
        let servers = LocalToolServer.configured(model.preferences)
        VStack(alignment:.leading,spacing:12) {
            ReviewSettings(model:model)
            ForEach([false,true],id:\.self) { images in
                Picker(images ? "Image search":"Web search",selection:Binding(get:{config.selected(images)},set:{ value in
                    model.preferences.set(value.rawValue,forKey:config.selection(images))
                    revision += 1
                })) {
                    ForEach(Provider.allCases.filter { $0.supports(images:images) && config.available($0) },id:\.self) { p in Text(p.label).tag(p) }
                }.accessibilityIdentifier(images ? "image-provider":"web-provider")
            }
            HStack {
                Picker("Provider",selection:$service) {
                    ForEach(Provider.allCases.filter(\.needsKey),id:\.self) { p in Text(p.label).tag(p) }
                }.labelsHidden().frame(width:94).onChange(of:service) { _,_ in key = ""; notice = "" }
                SecureField("API key",text:$key).accessibilityIdentifier("service-key")
                Button("Save") { save(key) }.disabled(key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty).accessibilityIdentifier("service-save")
                if config.available(service) { Button("Remove") { save("") }.accessibilityIdentifier("service-remove") }
            }
            #if FERRILA_JAMENDO
            let source = Jamendo.source
            let hint = source == .included ? "Built-in ID" : source == .saved ? "Saved ID" : "Client ID"
            HStack {
                Text("Jamendo").frame(width: 94, alignment: .leading)
                SecureField(hint, text: $jamendoID)
                    .accessibilityIdentifier("jamendo-client")
                Button("Save") { updateJamendo { try Jamendo.configure(jamendoID) } }
                    .disabled(jamendoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("jamendo-save")
                if source == .saved {
                    Button(Jamendo.hasIncludedID ? "Use Default" : "Remove") {
                        updateJamendo { try Jamendo.configure("") }
                    }.accessibilityIdentifier("jamendo-remove")
                        .frame(width: Jamendo.hasIncludedID ? 84 : nil, alignment: .trailing)
                } else if source == .included || source == .disabled {
                    Button(source == .included ? "Disable" : "Enable") {
                        updateJamendo { try Jamendo.enableIncluded(source == .disabled) }
                    }.accessibilityIdentifier("jamendo-default")
                        .frame(width: 84, alignment: .trailing)
                }
            }
            #endif
            Divider()
            Text("MCP").font(.headline)
            ForEach(servers.keys.sorted(),id:\.self) { name in
                HStack {
                    Text(name).lineLimit(1)
                    Spacer()
                    Text(servers[name]?.host ?? "").lineLimit(1).foregroundStyle(.secondary)
                    Button("Remove") {
                        LocalToolServer.register(name,address:nil,defaults:model.preferences)
                        revision += 1
                    }
                }
            }
            HStack {
                TextField("Name",text:$alias).frame(width:94)
                TextField("Server URL",text:$address)
                Button("Add") {
                    guard servers[alias] == nil, LocalToolServer.entry(alias,address) != nil else {
                        notice = "Use a unique name and a public HTTPS or loopback HTTP endpoint without credentials."
                        return
                    }
                    LocalToolServer.register(alias,address:address,defaults:model.preferences)
                    alias = ""; address = ""; notice = ""; revision += 1
                }.disabled(alias.isEmpty || address.isEmpty)
            }
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true) }
        }.padding(16).frame(width:394).controlSize(.small)
    }

    private func save(_ text:String) {
        do { try config.store(text,for:service); key = ""; notice = ""; revision += 1 }
        catch { notice = "Could not update the saved key." }
    }
    #if FERRILA_JAMENDO
    private func updateJamendo(_ apply: () throws -> Void) {
        do { try apply(); jamendoID = ""; notice = ""; revision += 1 }
        catch { notice = "Could not save the Jamendo Client ID." }
    }
    #endif
}

struct ReviewSettings:View {
    let model: AppModel
    @State var expanded = false
    @State private var endpoint = ""
    @State private var method = "POST"
    @State private var field = ""
    @State private var bearer = ""
    @State private var includeSubpaths = false
    @State private var notice = ""
    @State private var revision = 0
    private var settings:UserDefaults { model.preferences }

    var body:some View {
        let _ = revision
        let grants = OperationReview.grants(settings)
        Picker("Approvals",selection:Binding(get:{ OperationReview.mode(settings).rawValue },set:{ mode in
            settings.set(mode,forKey:OperationReview.modeKey)
            settings.set(UUID().uuidString,forKey:OperationReview.epochKey)
            revision += 1
        })) {
            Text("Auto Review").tag("automatic")
            Text("Ask Every Time").tag("ask")
        }.accessibilityIdentifier("review-mode")
        ForEach(grants.keys.sorted(),id:\.self) { key in
            HStack {
                Text(grants[key] ?? "").lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Revoke") { OperationReview.change(settings,key:key,value:nil); revision += 1 }
                    .accessibilityIdentifier("review-revoke")
            }
        }
        DisclosureGroup("API access",isExpanded:$expanded) {
            ForEach(ServiceAccess.entries(settings)) { item in
                HStack {
                    VStack(alignment:.leading,spacing:2) {
                        Text(item.method + " " + item.address)
                            .font(.system(.callout,design:.monospaced)).fixedSize(horizontal:false,vertical:true)
                            .textSelection(.enabled)
                        if item.includeSubpaths == true {
                            Text(model.userText("含子路径","Includes subpaths")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Remove") {
                        do { try item.revoke(settings); revision += 1 }
                        catch { notice = error.localizedDescription }
                    }
                }
            }
            HStack {
                Picker("Method",selection:$method) {
                    ForEach(["GET","POST","PUT","PATCH","DELETE"],id:\.self) { Text($0) }
                }.labelsHidden().frame(width:88)
                TextField(model.userText("HTTPS 或含端口的本机地址","HTTPS or local URL with port"),text:$endpoint)
            }
            SecureField("Bearer token (optional)",text:$bearer)
            Toggle(model.userText("包含子路径","Include subpaths"),isOn:$includeSubpaths)
                .frame(maxWidth:.infinity,alignment:.leading)
            if method == "POST" && !includeSubpaths { TextField("Read-only query field (optional)",text:$field) }
            Button("Add endpoint") {
                do {
                    try ServiceAccess.add(endpoint,method:method,queryField:method == "POST" && !includeSubpaths ? field : "",
                                          token:bearer,defaults:settings,includeSubpaths:includeSubpaths)
                    endpoint = ""; field = ""; bearer = ""; includeSubpaths = false; notice = ""; revision += 1
                } catch { notice = error.localizedDescription }
            }.disabled(endpoint.isEmpty)
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary) }
        }
        Divider()
    }
}
