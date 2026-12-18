import Foundation
import WebKit

// No file, path, value or selected record is persisted in a link. Both
// endpoints are bound to the actual result and local program, not a title.
struct CardLink:Codable,Equatable {
    struct Endpoint:Codable,Equatable {
        let view,result:UUID
        let key:String
        let program:FileVersion
    }
    struct Source:Codable,Equatable {
        let endpoint:Endpoint
        let type:String
    }
    let source:Source
    let target:Endpoint
    let epoch:String?

    static let defaultsKey="cardTransfer.links.v1"
    static func read(_ preferences:UserDefaults) -> [Self] {
        guard let data=preferences.data(forKey:defaultsKey) else { return [] }
        return (try? JSONDecoder().decode([Self].self,from:data)) ?? []
    }
}

extension AppModel {
    private func endpoint(_ id:UUID,key:String) -> CardLink.Endpoint? {
        guard !key.isEmpty, key.utf8.count<=256,let view=work.view(id),work.snapshot.trash?[id]==nil,
              let app=(view.markup ?? work.design(view.selected)?.markup)?.program else { return nil }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        guard let data=try? encoder.encode(app) else { return nil }
        return .init(view:id,result:view.selected,key:key,program:FileVersion(data))
    }
    private func reading(_ source:CardLink.Source) -> String? {
        let e=source.endpoint
        guard endpoint(e.view,key:e.key)==e, let item=work.artifact(e.result),item.issue==nil,item.runtimeIssue==nil,
              let bridge=transferBridges.first(where:{ $0.mount?.id==e.view }),
              let value=bridge.publishedReadings[e.key],value.utf8.count<=CardProgram.storageBudget,
              !JevRequestTriage.containsSensitiveText(value) else { return nil }
        return value
    }
    func linkSource(_ binding:CardObjects.Binding,key:String,value:CardRepresentation) -> CardLink.Source? {
        guard binding.current(), let e=endpoint(binding.view,key:key),e.result==binding.result,
              value.type.hasPrefix("text/") || value.type=="application/json" else { return nil }
        let source=CardLink.Source(endpoint:e,type:value.type)
        guard let text=String(data:value.bytes,encoding:.utf8),!JevRequestTriage.containsSensitiveText(text),
              text.utf8.count<=CardProgram.storageBudget else { return nil }
        binding.bridge?.publishedReadings[key]=text
        return source
    }
    func watchLinks(in bridge:CardObjects) {
        guard let binding=bridge.binding() else { return }
        let keys=Set(cardLinks.compactMap { link -> String? in
            let e=link.source.endpoint
            return e.view==binding.view && e.result==binding.result && link.epoch==binding.epoch ? e.key : nil
        })
        bridge.publishedReadings=bridge.publishedReadings.filter { keys.contains($0.key) }
        bridge.call("cardObjects.watch(keys)",["keys":Array(keys)])
    }
    private func canConnect(_ link:CardLink) -> Bool {
        var seen=Set([link.target.result])
        while true {
            if seen.contains(link.source.endpoint.result) { return false }
            let next=seen.union(cardLinks.filter { seen.contains($0.source.endpoint.result) }.map(\.target.result))
            if next==seen { return true }
            seen=next
        }
    }
    func link(_ source:CardLink.Source,to binding:CardObjects.Binding,key:String,pick:Int,point:[Double]) {
        guard let target=endpoint(binding.view,key:key), binding.current(),let bridge=binding.bridge else { return }
        let link=CardLink(source:source,target:target,epoch:binding.epoch)
        guard !cardLinks.contains(where:{$0.target==target}),canConnect(link) else {
            attachmentIssue=(binding.view,userText("该位置已有链接或会形成循环。","This input is linked or would create a loop."))
            return
        }
        follow(link,bridge:bridge,pick:pick,point:point)
    }
    func refreshLinks(in bridge:CardObjects,from result:UUID?=nil) {
        guard !cardLinks.isEmpty, let binding=bridge.binding() else { return }
        for link in cardLinks where link.target.view==binding.view && link.target.result==binding.result &&
            (result==nil || link.source.endpoint.result==result) {
            follow(link,bridge:bridge)
        }
    }
    private func follow(_ link:CardLink,bridge:CardObjects,pick:Int?=nil,point:[Double]?=nil) {
        let key=link.target.key
        guard let binding=bridge.binding(),let web=bridge.web else { return }
        guard binding.epoch==link.epoch, endpoint(binding.view,key:key)==link.target,let text=reading(link.source) else {
            bridge.delivered[key]=nil
            bridge.call("cardObjects.markLink(key,'broken');cardObjects.reflect([])",["key":key])
            return
        }
        let version=FileVersion(Data(text.utf8))
        if pick==nil && bridge.delivered[key]==version { return }
        guard bridge.linkJobs[key]==nil else { return }
        let job=UUID()
        bridge.linkJobs[key]=job
        Task { [weak self,weak bridge,weak web] in
            guard let self,let bridge,let web else { return }
            defer { if bridge.linkJobs[key]==job { bridge.linkJobs[key]=nil } }
            guard binding.current(),bridge.linkJobs[key]==job,
                  self.reading(link.source)==text, pick != nil || self.cardLinks.contains(link) else { return }
            let ok=try? await web.callAsyncJavaScript("return await cardObjects.follow(key,text,type,pick,point)",
                arguments:["key":key,"text":text,"type":link.source.type,"pick":pick as Any? ?? NSNull(),"point":point as Any? ?? NSNull()],
                in:nil,contentWorld:CardObjects.world) as? Bool
            guard binding.current(allowNewRevision:true),bridge.linkJobs[key]==job else { return }
            if ok != true {
                bridge.call("cardObjects.markLink(key,status)",["key":key,"status":pick==nil ? "broken":""])
                self.attachmentIssue=(binding.view,self.userText("链接未更新，请检查来源和接收区。","Link unavailable. Check the source and input."))
                return
            }
            if pick != nil {
                guard self.canConnect(link), self.reading(link.source) != nil else {
                    bridge.call("cardObjects.markLink(key,'')",["key":key])
                    return
                }
                self.cardLinks.append(link)
                for publisher in self.transferBridges where publisher.mount?.id==link.source.endpoint.view {
                    self.watchLinks(in:publisher)
                }
            }
            bridge.delivered[key]=version
            bridge.linkJobs[key]=nil
            if self.reading(link.source) != text { self.refreshLinks(in:bridge) }
        }
    }
    func disconnectPort(_ key:String,in binding:CardObjects.Binding) {
        guard binding.current(),let bridge=binding.bridge else { return }
        bridge.linkJobs[key]=nil
        bridge.delivered[key]=nil
        cardLinks.removeAll { $0.target.view==binding.view && $0.target.result==binding.result && $0.target.key==key }
        for source in transferBridges { watchLinks(in:source) }
        bridge.call("cardObjects.markLink(key,'');cardObjects.reflect([])",["key":key])
    }
    func brush(_ keys:[String],from binding:CardObjects.Binding) {
        guard binding.current(),keys.count<=256,keys.allSatisfy({$0.utf8.count<=128}) else { return }
        for link in cardLinks where link.epoch==binding.epoch && link.source.endpoint.view==binding.view &&
            link.source.endpoint.result==binding.result && reading(link.source) != nil {
            guard endpoint(link.target.view,key:link.target.key)==link.target else { continue }
            for bridge in transferBridges where bridge.binding()?.view==link.target.view {
                bridge.call("cardObjects.reflect(keys)",["keys":keys])
            }
        }
    }
    func invalidateTransfers(_ ids:Set<UUID>) {
        attachmentUndo.removeAll { !ids.isDisjoint(with:$0.owners) }
        attachmentRedo.removeAll { !ids.isDisjoint(with:$0.owners) }
        if let owner=attachmentSelection?.owner, ids.contains(owner) { attachmentSelection=nil }
        if let owner=cutBatch?.batch.owner,ids.contains(owner) { cutBatch=nil }
        if let owner=pendingTransfer?.source,ids.contains(owner) { endHandoff() }
        for bridge in transferBridges {
            for link in cardLinks where ids.contains(link.source.endpoint.view) && link.target.view==bridge.mount?.id {
                bridge.linkJobs[link.target.key]=nil
                bridge.call("cardObjects.markLink(key,'broken');cardObjects.reflect([])",["key":link.target.key])
            }
        }
        cardLinks.removeAll { ids.contains($0.target.view) }
    }
}
