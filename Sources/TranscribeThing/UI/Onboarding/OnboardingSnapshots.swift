import SwiftUI

/// Every onboarding step, plus the sub-states worth checking by eye.
enum OnboardingSnapshots {
    @MainActor static var entries: [SnapshotEntry] {
        [
            entry("onboarding-1-welcome", still: 2.25) { model in model.stage(step: .welcome) },

            entry("onboarding-2-permissions", context: { ctx in
                ctx.permissions = .preview(mic: .notDetermined, ax: .notDetermined)
            }) { model in
                model.stage(step: .permissions)
                model.fnKeyUsageOverride = .other("Emoji & Symbols")
            },
            entry("onboarding-2-permissions-partial", context: { ctx in
                ctx.permissions = .preview(mic: .granted, ax: .notDetermined)
            }) { model in
                model.stage(step: .permissions)
                model.accessibilityStaleOverride = true
            },
            entry("onboarding-2-permissions-granted") { model in model.stage(step: .permissions) },

            entry("onboarding-3-model", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .notInstalled])
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-downloading", context: { ctx in
                ctx.models = .preview(states: [
                    .gigaam: .downloading(DownloadProgress(fraction: 0.335, bytesReceived: 137_000_000,
                                                           totalBytes: 409_369_862, bytesPerSecond: 14_000_000,
                                                           secondsRemaining: 20)),
                ])
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-ready", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .ready])
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-optimizing", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .preparing(since: Date().addingTimeInterval(-24))])
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-load-failed", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .failed("Couldn’t load the model. Retry, or download it again.")],
                                      lastErrors: [.gigaam: .modelLoadFailed(.gigaam, "Corrupt weights")])
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-disk", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .notInstalled])
                ctx.account = .preview(status: .missing)
            }) { model in
                model.stage(step: .model)
                model.stageDisk(free: 412_000_000)
            },
            // Onboarding replayed with Gemini as the main model: its key under the GigaAM card.
            entry("onboarding-3-model-gemini-main", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .ready])
                ctx.settings.lineup.main = .gemini
            }) { model in model.stage(step: .model) },
            // Switch model rebound to right ⌘: the Gemini line names it.
            entry("onboarding-3-model-custom-switch", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .ready])
                ctx.settings.shortcuts[.switchModel] = .rightCommand
            }) { model in model.stage(step: .model) },
            // Gemini 4 Neon switched on after GigaAM: the line under the card names it.
            entry("onboarding-3-model-neon-step", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .ready])
                ctx.settings.lineup.move(.neon, to: 1)
                ctx.settings.lineup.setSwitchable(.neon, true)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-gemini-main-missing", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .notInstalled])
                ctx.settings.lineup.main = .gemini
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .model) },
            entry("onboarding-3-model-gemini-invalid", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .notInstalled])
                ctx.settings.lineup.main = .gemini
                ctx.account = .preview(status: .invalid("401"))
            }) { model in
                model.stage(step: .model)
                model.stageKey(draft: "sk-or-v1-...", replacing: true)
            },

            entry("onboarding-4-tryit") { model in model.stage(step: .tryIt) },
            // No working key: the optional "Switch to Gemini" row stays hidden.
            entry("onboarding-4-tryit-no-key", context: { ctx in
                ctx.account = .preview(status: .missing)
            }) { model in model.stage(step: .tryIt) },
            entry("onboarding-4-tryit-fn", still: 1.3) { model in
                model.stage(step: .tryIt)
                model.stagePressed([.fn], heldPTT: true)
            },
            entry("onboarding-4-tryit-success") { model in
                model.stage(step: .tryIt)
                model.stagePractice(messages: firstExchange, completed: [.pushToTalk],
                                    stat: PracticeStat(words: 18, seconds: 6.2))
            },
            entry("onboarding-4-tryit-handsfree", still: 1.7) { model in
                model.stage(step: .tryIt)
                model.stagePractice(messages: firstExchange, completed: [.pushToTalk],
                                    stat: PracticeStat(words: 18, seconds: 6.2))
                model.stagePressed([.fn, .space], heldPTT: true, triedHandsFree: true, latched: true)
            },
            entry("onboarding-4-tryit-complete") { model in
                model.stage(step: .tryIt)
                model.stagePractice(
                    messages: firstExchange + [
                        ChatMessage(sender: .me, text: "Probably the farmers market in the morning and then a long lunch with Sam."),
                        ChatMessage(sender: .alex, text: OnboardingModel.alexAfterSecond),
                        ChatMessage(sender: .note, text: OnboardingModel.cancelNote),
                    ],
                    completed: [.pushToTalk, .handsFree, .cancel],
                    stat: PracticeStat(words: 16, seconds: 4.9))
            },
            entry("onboarding-4-tryit-hands-free-hint") { model in
                model.stage(step: .tryIt)
                model.stagePractice(
                    messages: firstExchange + [
                        ChatMessage(sender: .me, text: "Probably the farmers market in the morning."),
                        ChatMessage(sender: .alex, text: OnboardingModel.alexAfterSecond),
                    ],
                    completed: [.pushToTalk], stat: PracticeStat(words: 7, seconds: 2.4), hint: .tryHandsFree)
            },
            entry("onboarding-4-tryit-keyboard-hint") { model in
                model.stage(step: .tryIt)
                model.stageKeyboardHint(true)
            },
            entry("onboarding-4-tryit-preparing", context: { ctx in
                ctx.models = .preview(states: [.gigaam: .preparing(since: Date().addingTimeInterval(-12))])
            }) { model in model.stage(step: .tryIt) },
            entry("onboarding-4-tryit-downloading", context: { ctx in
                ctx.models = .preview(states: [
                    .gigaam: .downloading(DownloadProgress(fraction: 0.62, bytesReceived: 254_000_000,
                                                           totalBytes: 409_369_862, secondsRemaining: 12)),
                ])
            }) { model in
                model.stage(step: .tryIt)
                model.stagePressed([.fn], heldPTT: true)
            },

            // The keys past push to talk (`--only onboarding-5`), each scene once it has played out, and on its way.
            entry("onboarding-5-more-polish", still: 2.3) { model in model.stage(step: .more, feature: .polish) },
            entry("onboarding-5-more-polish-pasted", still: 5.4) { model in model.stage(step: .more, feature: .polish) },
            entry("onboarding-5-more-instruct", still: 2.3) { model in model.stage(step: .more, feature: .instruct) },
            entry("onboarding-5-more-instruct-card", still: 4.8) { model in model.stage(step: .more, feature: .instruct) },
            entry("onboarding-5-more-instruct-pasted", still: 6.6) { model in model.stage(step: .more, feature: .instruct) },
            entry("onboarding-5-more-read-waiting", still: 1.7) { model in model.stage(step: .more, feature: .readAloud) },
            entry("onboarding-5-more-read", still: 4.4) { model in model.stage(step: .more, feature: .readAloud) },
            entry("onboarding-5-more-summary", still: 11.4) { model in model.stage(step: .more, feature: .readAloud) },
            entry("onboarding-5-more-dictionary", still: 1.6) { model in model.stage(step: .more, feature: .dictionary) },
            entry("onboarding-5-more-dictionary-added", still: 4.6) { model in model.stage(step: .more, feature: .dictionary) },

            // Calls (`--only onboarding-6`): Chrome and Arc to install, Safari not yet.
            entry("onboarding-6-calls", still: 1.2, context: { ctx in
                ctx.browserExtension = .preview(browsers: [PreviewFixtures.chrome, PreviewFixtures.arc,
                                                           PreviewFixtures.safari])
            }) { model in model.stage(step: .calls) },
            entry("onboarding-6-calls-no-browsers", still: 1.2, context: { ctx in
                ctx.browserExtension = .preview(browsers: [])
                ctx.settings.callRecording = .automatic
            }) { model in model.stage(step: .calls) },
            // Install clicked for Chrome: its steps under the row, its extensions page on the stage (Developer mode
            // called out, then the folder on its way in).
            entry("onboarding-6-calls-installing", still: 0.6, context: { ctx in
                ctx.browserExtension = .preview(browsers: [PreviewFixtures.chrome, PreviewFixtures.arc,
                                                           PreviewFixtures.firefox, PreviewFixtures.safari])
            }) { model in
                model.stage(step: .calls)
                model.stageInstalling([PreviewFixtures.chrome.id])
            },
            entry("onboarding-6-calls-installing-drag", still: 2.7, context: { ctx in
                ctx.browserExtension = .preview(browsers: [PreviewFixtures.chrome, PreviewFixtures.arc,
                                                           PreviewFixtures.firefox, PreviewFixtures.safari])
            }) { model in
                model.stage(step: .calls)
                model.stageInstalling([PreviewFixtures.chrome.id])
            },
            // Chrome connected in two profiles, Arc in one: checks, and the extension's card on the stage.
            entry("onboarding-6-calls-connected", still: 1.2, context: { ctx in
                ctx.browserExtension = .preview(
                    browsers: [PreviewFixtures.chrome, PreviewFixtures.arc, PreviewFixtures.firefox, PreviewFixtures.safari],
                    connections: PreviewFixtures.connections(PreviewFixtures.chrome, profiles: 2)
                        + PreviewFixtures.connections(PreviewFixtures.arc, profiles: 1))
            }) { model in
                model.stage(step: .calls)
                model.stageInstalling([PreviewFixtures.arc.id, PreviewFixtures.chrome.id])
            },

            entry("onboarding-7-done", still: 0.42) { model in model.stage(step: .done) },
            entry("onboarding-7-done-gemini", still: 0.42, context: { ctx in
                ctx.settings.lineup.main = .gemini
            }) { model in model.stage(step: .done) },
            entry("onboarding-7-done-neon", still: 0.42, context: { ctx in
                ctx.settings.lineup.main = .neon
            }) { model in model.stage(step: .done) },
        ]
    }

    @MainActor private static var firstExchange: [ChatMessage] {
        [
            ChatMessage(sender: .alex, text: OnboardingModel.alexOpening),
            ChatMessage(sender: .me, text: "Heading to the studio to finish the onboarding designs, then a quick run before dinner."),
            ChatMessage(sender: .alex, text: OnboardingModel.alexAfterFirst),
        ]
    }

    @MainActor private static func entry(_ name: String, still: Double = 1.0,
                                         context: @escaping @MainActor (inout OnboardingContext) -> Void = { _ in },
                                         configure: @escaping @MainActor (OnboardingModel) -> Void) -> SnapshotEntry {
        SnapshotEntry(name, width: OnboardingLayout.window.width, height: OnboardingLayout.window.height) { env in
            var ctx = OnboardingContext(env: env)
            // A fresh install, not the preview fixture's completed setup.
            ctx.settings.onboardingCompleted = false
            ctx.freeDiskBytes = { 212_400_000_000 }
            context(&ctx)
            let model = OnboardingModel(context: ctx)
            configure(model)
            return OnboardingView(model: model).environment(\.onboardingStillTime, still)
        }
    }
}
