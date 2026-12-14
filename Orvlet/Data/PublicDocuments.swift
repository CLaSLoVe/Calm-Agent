import Foundation
import PDFKit

struct DocumentReference: Codable {
    let url: String
    let excerpt: String?
    var observationID:String?

    static let fields:[String:Any] = [
        "type":"object","properties":["observation":["type":"string"],
            "passage":["type":"string","description":"Optional slice identifier returned with an opened passage. The host copies its actual text."],
            "excerpt":["type":"string","description":"Optional exact contiguous quotation if a specific phrase is needed; omit for a link alone."]],
        "required":["observation"]
    ]
    static func passages(_ text:String, offset:Int) -> [[String:String]] {
        let window = text.dropFirst(min(offset,text.count)).prefix(8000)
        var out=[[String:String]](), pos=offset, rest=window[...]
        while !rest.isEmpty {
            let chunk=rest.prefix(640)
            out.append(["id":String(pos)+"+"+String(chunk.count),"text":String(chunk)])
            rest=rest.dropFirst(chunk.count);pos+=chunk.count
        }
        return out
    }
    init(sample: APIDataService.Sample, excerpt: String?, observationID:String?=nil) throws {
        self.observationID=observationID
        guard sample.isPublicDocument, let body = sample.response as? [String:String], body["url"] == sample.url,
              let text = body["text"], let _ = try? PublicDataClient.url(sample.url) else {
            throw ToolArgumentError(path:"$.references",issue:"Attach a public document you have actually opened")
        }
        if let excerpt, excerpt.isEmpty || !text.contains(excerpt) {
            throw ToolArgumentError(path:"$.references.excerpt",issue:"Copy a contiguous passage verbatim from that document, or omit the optional quotation")
        }
        self.url = sample.url
        self.excerpt = excerpt
    }
}

enum AnswerLinks {
    static let authoredSchema: [String:Any] = ["type":"array","items":["type":"string"],
        "description":"Only for links the human wants to author, format or illustrate without checking the remote contents. List their exact URLs. Sources offered as evidence must be opened instead."]
    nonisolated static func key(_ url:URL) -> String {
        var parts = URLComponents(url:url,resolvingAgainstBaseURL:false)
        parts?.fragment = nil
        return parts?.string ?? url.absoluteString
    }
    static func destinations(_ text:String) -> Set<URL> {
        guard let rich = try? AttributedString(markdown:text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace)) else { return [] }
        var urls = Set<URL>()
        let detector = try? NSDataDetector(types:NSTextCheckingResult.CheckingType.link.rawValue)
        for run in rich.runs {
            if let url = run.link { urls.insert(url); continue }
            if run.inlinePresentationIntent?.contains(.code) == true { continue }
            let segment = String(rich[run.range].characters)
            for match in detector?.matches(in:segment,range:NSRange(segment.startIndex...,in:segment)) ?? [] {
                if let url = match.url { urls.insert(url) }
            }
        }
        return Set(urls.filter { ["http","https"].contains($0.scheme?.lowercased() ?? "") })
    }
    static func missing(in text:String, authored:[String], observed:[String]) -> [String] {
        let known = Set((authored + observed).compactMap(URL.init(string:)).map(key))
        return destinations(text).filter { !known.contains(key($0)) }.map(\.absoluteString).sorted()
    }
}

enum PublicDocuments {
    nonisolated private static func normalized(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator:" ") }

    typealias Reading = (url:URL,text:String,sections:[String]?,coverage:String,links:[[String:String]])
    nonisolated static func read(_ url: URL, byteOffset:Int=0) async throws -> Reading {
        let window = try await PublicDataClient.window(url,accept:"text/html, application/pdf, text/plain",limit:4_000_000,redirects:3,partialText:true,offset:byteOffset)
        return try parse(window,byteOffset:byteOffset)
    }

    nonisolated static func parse(_ window: PublicDataClient.Window, byteOffset:Int) throws -> Reading {
        let data=window.data,response=window.response
        var parsedSubset=false
        try Task.checkCancellation()
        let text: String
        var sections:[String]?
        var links = [[String:String]]()
        if data.starts(with: Data("%PDF-".utf8)), let pdf = PDFDocument(data:data) {
            parsedSubset=pdf.pageCount>16
            text = (0..<min(16,pdf.pageCount)).compactMap { pdf.page(at:$0)?.string }.joined(separator:" ")
        } else if response.mimeType == "text/html" {
            let doc = try XMLDocument(data:data,options:[.documentTidyHTML,.nodeLoadExternalEntitiesNever])
            for node in try doc.nodes(forXPath:"//script|//style|//nav|//header//nav|//footer|//noscript") { node.detach() }
            sections=Array((try doc.nodes(forXPath:"//*[@id]/@id|//a[@name]/@name")).compactMap(\.stringValue).filter{!$0.isEmpty && $0.utf8.count<=240}.prefix(2048))
            // Untrusted leads only. Opening a page never fetches linked assets or grants access.
            if let origin = response.url, byteOffset == 0 {
                // Foundation's HTML tidy pass drops HTML5 media elements. Keep the
                // original element attributes separate from normalized reading text.
                let elements = (try? XMLDocument(data:data,options:[.documentTidyXML,.nodeLoadExternalEntitiesNever])) ?? doc
                let base = try elements.nodes(forXPath:"//base/@href").first?.stringValue.flatMap { URL(string:$0,relativeTo:origin)?.absoluteURL } ?? origin
                var seen = Set<URL>()
                for node in try elements.nodes(forXPath:"//*[not(ancestor::script or ancestor::style) and ((@src and (self::img or self::audio or self::video or self::source)) or (self::a and @href))]").prefix(512) {
                    guard let element = node as? XMLElement, let tag = element.name?.lowercased(),
                          let raw = element.attribute(forName:tag == "a" ? "href":"src")?.stringValue,
                          !raw.isEmpty, raw.utf8.count <= 2000, !raw.hasPrefix("#"),
                          let url = URL(string:raw,relativeTo:base)?.absoluteURL,
                          (try? PublicDataClient.url(url.absoluteString)) != nil, seen.insert(url).inserted else { continue }
                    let label = element.attribute(forName:"alt")?.stringValue ?? element.attribute(forName:"title")?.stringValue ?? element.stringValue ?? ""
                    links.append(["url":url.absoluteString,"element":tag,"label":String(normalized(label).prefix(100))])
                    if links.count == 96 { break }
                }
            }
            let blocks:Set<String>=["address","article","aside","blockquote","br","dd","div","dl","dt","h1","h2","h3","h4","h5","h6","hr","li","p","pre","section","td","th","tr"]
            var pieces=[String]()
            func append(_ node:XMLNode) {
                if node.kind == .text { pieces.append(node.stringValue ?? ""); return }
                let block=blocks.contains(node.name?.lowercased() ?? "")
                if block { pieces.append(" ") }
                for child in node.children ?? [] { append(child) }
                if block { pieces.append(" ") }
            }
            for node in try doc.nodes(forXPath:"//head/title|//body") { append(node); pieces.append(" ") }
            text=pieces.joined()
        } else if response.mimeType == "text/plain" { text = String(decoding:data,as:UTF8.self) }
        else { throw PipelineFailure.execution }
        let rawText=normalized(text)
        let passage = String(rawText.prefix(200000))
        let isPartial=window.partial || parsedSubset || passage.count<rawText.count
        let coverage=isPartial ? "Partial source observation. Retrieved bytes \(byteOffset)..<\(byteOffset+data.count); retained \(passage.count) normalized characters. A missing phrase in this observation does not prove absence from the full document." : "Full bounded response, normalized for reading."
        guard !passage.isEmpty || !links.isEmpty, let url = response.url else { throw PipelineFailure.execution }
        return (url, passage, window.partial ? nil : sections,coverage,links)
    }
}
