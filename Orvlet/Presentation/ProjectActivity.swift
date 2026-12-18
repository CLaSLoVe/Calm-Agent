import SwiftUI
import Combine
import WebKit

enum ProjectSignal: String, CaseIterable, Codable {
    case activity, pulse, audio

    // A 1.14.0 project can still require real output without prescribing its design.
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let signal = Self(rawValue: value == "contrast" ? "audio" : value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown project signal.")
        }
        self = signal
    }

    static let guidance = """
    Optional CSS --ink,--muted,--accent,--soft,--line, .calm-value, .calm-row, .calm-primary. Report ongoing state via activity('running'|'paused'|'idle',shortReading,strength=0) on changes. Optional onToggle(fn) binds the capsule control. playSound(hz,seconds,gain,wave) or playSound(Float32Array) plays local PCM. Signal checks observe activity (start and stop), pulse (recurring strength > 0, range 0..1), audio (non-silent output).
    """
}

@MainActor
final class ProjectActivity: ObservableObject {
    enum Phase: String { case idle, running, paused }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var reading = ""
    @Published private(set) var strength = 0.0
    @Published private(set) var canToggle = false
    private var decay: Task<Void,Never>?
    var toggle: (() -> Void)?

    func update(_ phase: Phase, reading: String, pulse: Double, toggle: Bool) {
        if self.phase != phase { self.phase = phase }
        if self.reading != reading { self.reading = reading }
        if canToggle != toggle { canToggle = toggle }
        if phase != .running {
            decay?.cancel()
            if strength != 0 { strength = 0 }
        } else if pulse > 0 {
            decay?.cancel()
            strength = min(1, pulse)
            decay = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(115))
                if !Task.isCancelled { self?.strength = 0 }
            }
        }
    }
}

struct ProjectActivityControl: View {
    let model: AppModel
    let task: SideTask
    @ObservedObject var signal: ProjectActivity
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let running = signal.phase == .running
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        let pulse = model.motionReduced ? 0 : signal.strength
        let state = running ? model.userText("运行中", "Running") : model.userText("已暂停", "Paused")
        HStack(spacing: 4) {
            Button { model.toggleTaskPresentation(task.id) } label: {
                HStack(spacing: 5) {
                    TaskActivityGlyph(model: model, task: task)
                        .overlay(alignment: .bottomTrailing) {
                            if running {
                                Circle().fill(tint.opacity(0.7 + 0.3 * pulse)).frame(width: 5, height: 5)
                                    .background(Circle().fill(tint.opacity(0.2 * pulse)).frame(width: 10, height: 10))
                                    .animation(model.motionReduced ? nil : .easeOut(duration: 0.07), value: pulse)
                            }
                        }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(task.title).font(.system(size: 10, weight: .medium)).truncationMode(.middle)
                        Text(signal.reading.isEmpty ? state : signal.reading)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .monospacedDigit().foregroundStyle(running ? tint : .secondary)
                    }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.buttonStyle(TaskCardButtonStyle(model: model, id: task.id, opensTask: true))
                .accessibilityLabel(task.title + ", " + state + " " + signal.reading)
            if signal.canToggle {
                Button { signal.toggle?() } label: {
                    Image(systemName: running ? "pause.fill" : "play.fill")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }.buttonStyle(CalmButtonStyle())
                    .help(running ? model.userText("暂停", "Pause") : model.userText("继续", "Resume"))
                    .accessibilityIdentifier("activity-toggle-" + task.id.uuidString)
            }
        }.frame(width: 108, height: 28)
    }
}

@MainActor
extension CardAppSession {
    // Activity is transient and scoped to this mounted document. A page message never grants
    // permission to invoke a host action, update stored state or control a different project.
    static let activityBridge = """
        let toggleHandler, soundContext;
        const reportSignal = data => dispatchEvent(new CustomEvent('ferrila-activity',{detail:JSON.stringify(data)}));
        const activity = (phase,reading='',pulse=0) => {
          if(phase==='paused' && soundContext?.state==='running')soundContext.suspend();
          reportSignal({phase,reading:String(reading).slice(0,48),pulse:Number(pulse)||0,toggle:!!toggleHandler});
        };
        const onToggle = fn => { if(typeof fn==='function')toggleHandler=fn };
        addEventListener('ferrila-toggle',()=>toggleHandler?.());
        let observedOutput = false;
        const observePCM = pcm => {
          if(observedOutput)return;
          let peak=0,power=0;
          for(let i=0;i<pcm.length;i++){
            peak=Math.max(peak,Math.abs(pcm[i])); power+=pcm[i]*pcm[i];
          }
          const rms=Math.sqrt(power/pcm.length);
          if(peak>0.0001 && rms>0.00001){ observedOutput=true;reportSignal({peak,rms}); }
        };
        if(probing && typeof AudioNode!=='undefined'){
          // A muted sink observes native Web Audio graphs too. Keep real playback untouched.
          const sinks=new WeakMap(), connect=AudioNode.prototype.connect, disconnect=AudioNode.prototype.disconnect;
          AudioNode.prototype.connect=function(dest,...args){
            const ctx=this.context;
            if(dest!==ctx.destination || !(ctx instanceof AudioContext))return connect.call(this,dest,...args);
            let sink=sinks.get(ctx);
            if(!sink){
              sink=ctx.createScriptProcessor(2048,2,1);
              sink.onaudioprocess=e=>{
                const input=e.inputBuffer;
                for(let i=0;i<input.numberOfChannels;i++)observePCM(input.getChannelData(i));
              };
              sinks.set(ctx,sink);connect.call(sink,dest);
              if(ctx.state==='suspended')ctx.resume().catch(()=>{});
            }
            connect.call(this,sink,...args);
            return dest;
          };
          AudioNode.prototype.disconnect=function(...args){
            if(args[0]===this.context.destination && sinks.has(this.context))args[0]=sinks.get(this.context);
            return disconnect.apply(this,args);
          };
        }
        const playSound = (hz, seconds=.08, gain=.16, wave='sine') => {
          const rate=44100, raw=hz instanceof Float32Array;
          if(!raw && !(hz>0 && hz<rate/2 && seconds>0 && seconds<=30))throw RangeError('Invalid sound');
          if(raw && (!hz.length || hz.length>rate*30))throw RangeError('Invalid samples');
          const pcm=raw?hz:new Float32Array(Math.round(seconds*rate));
          if(!raw)for(let i=0;i<pcm.length;i++){
            const phase=(hz*i/rate)%1;
            const v=wave==='triangle'?1-4*Math.abs(phase-.5):wave==='square'?(phase<.5?1:-1):
              wave==='sawtooth'?2*phase-1:Math.sin(2*Math.PI*phase);
            pcm[i]=v*Math.min(1,Math.max(0,gain))*Math.min(1,i/80,(pcm.length-i)/180);
          }
          if(probing) { observePCM(pcm); return; }
          const ctx=soundContext??=new AudioContext();
          if(ctx.state==='suspended')ctx.resume();
          const buf=ctx.createBuffer(1,pcm.length,rate);
          buf.copyToChannel(pcm,0);
          const src=ctx.createBufferSource();src.buffer=buf;src.connect(ctx.destination);src.start();
        };
        addEventListener('ferrila-dispose',()=>soundContext?.close(),{once:true});
        """

    func receiveActivity(_ value: [String:Any]) {
        if isolated, let peak = value["peak"] as? Double, let rms = value["rms"] as? Double,
           peak > 0.0001, rms > 0.00001 {
            observedAudio = true
            return
        }
        guard let name = value["phase"] as? String, let phase = ProjectActivity.Phase(rawValue:name),
              let text = value["reading"] as? String, let pulse = value["pulse"] as? Double else { return }
        let toggle = value["toggle"] as? Bool == true
        activity.update(phase, reading:String(text.prefix(36)),pulse:pulse,toggle:toggle)
        if phase == .running {
            didRun = true
            if pulse > 0 { pulseCount += 1 }
        } else if didRun { didStop = true }
        onActivity?(phase)
    }

    func observeSignals() async throws {
        guard activity.phase == .running, !waitedForSignals else { return }
        waitedForSignals = true
        let deadline = ContinuousClock.now + .seconds(2.5)
        while ContinuousClock.now < deadline && activity.phase == .running {
            if (!probeSignals.contains(.pulse) || pulseCount >= 2) &&
               (!probeSignals.contains(.audio) || observedAudio) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func verifySignals() async throws {
        func missing(_ issue: String) -> ToolArgumentError {
            ToolArgumentError(path:"$.app.checks", issue:issue,checkFailure:.coverage)
        }
        if probeSignals.contains(.activity) || probeSignals.contains(.pulse) {
            guard didRun else { throw missing("Exercise the ongoing effect. Call activity('running', reading) when it starts.") }
            guard didStop else { throw missing("Exercise pause or stop too. Report activity('paused' or 'idle', reading) on the transition.") }
        }
        if probeSignals.contains(.pulse) && pulseCount < 2 {
            throw missing("Observe recurring events with positive activity strength, including at least two events at a test speed.")
        }
        // A one-shot output may arrive asynchronously. Wait once at the end, never
        // once per setup step while the app has not even been started.
        if probeSignals.contains(.audio), !observedAudio {
            let deadline = ContinuousClock.now + .milliseconds(600)
            while !observedAudio && !waitedForSignals && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            guard observedAudio else { throw missing("No non-silent output was observed during the checks.") }
        }
    }
}
