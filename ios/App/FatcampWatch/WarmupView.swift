import SwiftUI

/// The warm-up: 2–3 easy movements for the area being trained (~10 min). Tap
/// one when it's done. It doesn't count toward sets or points; "Start lifting"
/// goes on to the first movement whether every item is ticked or not.
struct WarmupView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var coach: Coach

    var body: some View {
        List {
            if let w = store.session?.warmup {
                Section {
                    ForEach(w.moves) { item in
                        Button {
                            store.setWarmup(item.i, !item.done)
                            Buzz.set()
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(item.done ? Color.fcAccent : Color.fcDim)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.n).fcHeading(13, lines: 2)
                                    Text(item.dose).font(.system(size: 11)).foregroundStyle(Color.fcDim).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }
                            .opacity(item.done ? 0.6 : 1)
                        }
                        .accessibilityValue(item.done ? "Done" : "Not done")
                    }
                } header: {
                    Text("~\(w.mins) min · not counted").fcEyebrow(8)
                }

                Button { coach.startLifting() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "dumbbell.fill")
                        Text("Start lifting").fcHeading(14, lines: 1)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.fcAccent)
                .listRowBackground(Color.clear)
            } else {
                Text("No warm-up on this session.").font(.footnote)
            }
        }
        .navigationTitle("Warm-up")
    }
}
