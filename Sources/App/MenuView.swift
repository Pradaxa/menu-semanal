import SwiftUI
import UIKit

// MARK: - Tab Menú

struct MenuView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.colorScheme) private var scheme
    @State private var slotPicker: SlotTarget?
    @State private var generating = false
    @State private var aiMode = false
    @State private var aiProgress: Double = 0
    @State private var aiStage = ""
    @State private var notice: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct SlotTarget: Identifiable {
        var day: Int
        var meal: String
        var weekKey: String
        var id: String { "\(weekKey)-\(day)-\(meal)" }
    }

    private var weekKey: String { store.weekSel }
    private var resolved: AppStore.ResolvedMenu { store.resolved(weekKey) }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
            ScrollView {
                VStack(spacing: 14) {
                    Text("Menú semanal")
                        .font(.largeTitle.bold())
                        .foregroundStyle(Color.ink(scheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                    weekNavigator
                    actionButtons
                    if resolved.menu.slots.isEmpty && !resolved.confirmed {
                        emptyHero
                    }
                    ForEach(0..<7, id: \.self) { day in
                        dayCard(day)
                            .contentTransition(.opacity)
                            .id(day)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
                .background(WeekSwipeBridge(onChange: changeWeek).allowsHitTesting(false))
                .animation(.appSpring, value: resolved.menu.slots)
                .animation(.appSpring, value: resolved.confirmed)
            }
            .background(AppBackground())
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                let args = ProcessInfo.processInfo.arguments
                if let i = args.firstIndex(of: "-screenshot"), i + 1 < args.count, args[i + 1] == "menu-scroll" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        scroll.scrollTo(2, anchor: .top)
                    }
                }
                if let i = args.firstIndex(of: "-screenshot"), i + 1 < args.count, args[i + 1] == "menu-progreso" {
                    generating = true
                    aiMode = true
                    aiProgress = 0.45
                    aiStage = "Límite por minuto de Google. Reintento en 12 s…"
                }
                if let i = args.firstIndex(of: "-screenshot"), i + 1 < args.count, args[i + 1] == "menu-picker" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        slotPicker = SlotTarget(day: 2, meal: "comida", weekKey: weekKey)
                    }
                }
            }
            .sheet(item: $slotPicker) { target in
                SlotPickerSheet(day: target.day, meal: target.meal, weekKey: target.weekKey)
                    .environmentObject(store)
            }
            .alert("Aviso", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("Vale", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
            }
        }
    }

    private func changeWeek(_ direction: Int) {
        let next = Week.add(direction, to: weekKey)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            store.weekSel = next
        }
    }

    private var weekNavigator: some View {
        HStack {
            Button { changeWeek(-1) } label: {
                Image(systemName: "chevron.left.circle.fill").font(.title2)
            }
            .accessibilityLabel("Semana anterior")
            Spacer()
            VStack(spacing: 2) {
                Text(Week.label(for: weekKey))
                    .font(.headline)
                    .accessibilityIdentifier("menu-week")
                    .contentTransition(.opacity)
                if resolved.confirmed {
                    Label("Confirmado", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(Color.tealScheme(scheme))
                }
            }
            Spacer()
            Button { changeWeek(1) } label: {
                Image(systemName: "chevron.right.circle.fill").font(.title2)
            }
            .accessibilityLabel("Semana siguiente")
        }
        .tint(Color.tealScheme(scheme))
        .padding(.horizontal, 8)
    }

    private var emptySlots: Int {
        14 - resolved.menu.slots.count
    }

    private var emptyHero: some View {
        GlassCard {
            VStack(spacing: 8) {
                Text("🤔")
                    .font(.largeTitle)
                Text("¿Qué comemos esta semana?")
                    .font(.headline)
                Text("Pulsa Generar menú y te propongo una semana con tus reglas. Luego la dejas a tu gusto.")
                    .font(.callout)
                    .foregroundStyle(Color.ink2(scheme))
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }

    @ViewBuilder
    private var actionButtons: some View {
        if resolved.confirmed {
            Button {
                store.reopen(weekKey)
            } label: {
                Label("Editar este menú", systemImage: "pencil")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(Color.tealScheme(scheme))
        } else {
            HStack(spacing: 10) {
                if store.geminiKey.isEmpty {
                    Button {
                        runGenerate(fillOnly: false)
                    } label: {
                        Label(resolved.menu.slots.isEmpty ? "Generar menú" : "Regenerar", systemImage: "wand.and.stars")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.tealScheme(scheme))
                    .disabled(generating || store.dishes.isEmpty)
                } else {
                    Button {
                        runGenerate(fillOnly: false)
                    } label: {
                        Label(resolved.menu.slots.isEmpty ? "Generar menú con IA" : "Regenerar con IA", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(MagicButtonStyle())
                    .disabled(generating || store.dishes.isEmpty)
                }

                if !resolved.menu.slots.isEmpty && emptySlots > 0 {
                    if store.geminiKey.isEmpty {
                        Button {
                            runGenerate(fillOnly: true)
                        } label: {
                            Label("Completar huecos", systemImage: "sparkles")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(Color.tealScheme(scheme))
                        .disabled(generating || store.dishes.isEmpty)
                    } else {
                        Button {
                            runGenerate(fillOnly: true)
                        } label: {
                            Label("Completar con IA", systemImage: "sparkles")
                        }
                        .buttonStyle(MagicButtonStyle())
                        .disabled(generating || store.dishes.isEmpty)
                    }
                }
            }
            if !resolved.menu.slots.isEmpty {
                Button {
                    store.confirm(weekKey)
                } label: {
                    Label("Confirmar menú", systemImage: "checkmark.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0.145, green: 0.671, blue: 0.373))
            }
        }
        if generating {
            if aiMode {
                GlassCard {
                    VStack(spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(aiStage.isEmpty ? "Preparando…" : aiStage)
                                .font(.callout)
                                .foregroundStyle(Color.ink2(scheme))
                                .lineLimit(2)
                            Spacer(minLength: 8)
                            Text("\(Int((aiProgress * 100).rounded()))%")
                                .font(.callout.bold().monospacedDigit())
                                .foregroundStyle(Color.ink(scheme))
                        }
                        ProgressView(value: aiProgress, total: 1)
                            .tint(Color.tealScheme(scheme))
                    }
                }
                .transition(.opacity)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Generando con tus reglas…")
                        .font(.callout)
                        .foregroundStyle(Color.ink2(scheme))
                }
            }
        }
    }

    private func runGenerate(fillOnly: Bool) {
        generating = true
        aiMode = !store.geminiKey.isEmpty
        aiProgress = 0
        aiStage = ""
        if aiMode { LiveProgress.start() }
        store.generate(fillOnly: fillOnly, in: weekKey, useAI: aiMode,
                       progress: { p, m in
                           aiProgress = p
                           aiStage = m
                           LiveProgress.update(p, m)
                       },
                       completion: { warning in
                           generating = false
                           if warning == nil { LiveProgress.finish() } else { LiveProgress.cancel() }
                           if let warning = warning { notice = warning }
                       })
    }

    private func dayCard(_ day: Int) -> some View {
        let date = Week.dayDate(weekKey, day)
        let dayNum = Week.calendar.component(.day, from: date)
        let isToday = weekKey == Week.currentKey && day == Week.todayIndex()
        return GlassCard {
            VStack(spacing: 4) {
                HStack {
                    Text("\(Week.dayNames[day]) \(dayNum)")
                        .font(.headline)
                        .foregroundStyle(isToday ? Color.tealScheme(scheme) : Color.ink(scheme))
                    if isToday {
                        Text("Hoy")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.tealScheme(scheme).opacity(0.18)))
                            .foregroundStyle(Color.tealScheme(scheme))
                    }
                    Spacer()
                }
                slotRow(day: day, meal: "comida", label: "Comida", dot: .orange)
                slotRow(day: day, meal: "cena", label: "Cena", dot: Color(red: 0.357, green: 0.553, blue: 0.937))
            }
        }
    }

    private func slotRow(day: Int, meal: String, label: String, dot: Color) -> some View {
        let slot = resolved.menu.slots.first { $0.day == day && $0.meal == meal }
        return Button {
            slotPicker = SlotTarget(day: day, meal: meal, weekKey: weekKey)
        } label: {
            HStack(spacing: 10) {
                Circle().fill(dot).frame(width: 9, height: 9)
                Text(label)
                    .font(.caption)
                    .foregroundStyle(Color.ink2(scheme))
                    .frame(width: 52, alignment: .leading)
                if let slot = slot {
                    Text(store.slotTitle(slot.dishId))
                        .font(.body)
                        .foregroundStyle(Color.ink(scheme))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                } else {
                    Text("Sin plato")
                        .font(.body)
                        .foregroundStyle(Color.ink2(scheme).opacity(0.6))
                        .italic()
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.ink2(scheme).opacity(0.5))
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("menu-slot-\(day)-\(meal)")
    }
}

/// Reconoce solo gestos claramente horizontales en el scroll de Menú.
/// No desplaza ni desactiva el contenedor; el scroll vertical y los toques
/// de los botones siguen a cargo de UIKit.
private struct WeekSwipeBridge: UIViewRepresentable {
    let onChange: (Int) -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isUserInteractionEnabled = false
        view.onChange = onChange
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.disconnect()
    }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var onChange: ((Int) -> Void)?
        private weak var scroll: UIScrollView?
        private lazy var pan: UIPanGestureRecognizer = {
            let recognizer = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
            recognizer.delegate = self
            recognizer.minimumNumberOfTouches = 1
            recognizer.maximumNumberOfTouches = 1
            recognizer.cancelsTouchesInView = false
            return recognizer
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            disconnect()
            guard window != nil else { return }
            var candidate = superview
            while let parent = candidate {
                if let parentScroll = parent as? UIScrollView {
                    scroll = parentScroll
                    parentScroll.addGestureRecognizer(pan)
                    return
                }
                candidate = parent.superview
            }
        }

        func disconnect() {
            scroll?.removeGestureRecognizer(pan)
            scroll = nil
        }

        override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y) * 1.4
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other === scroll?.panGestureRecognizer
        }

        @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let offset = gesture.translation(in: gesture.view)
            guard abs(offset.x) > 64, abs(offset.x) > abs(offset.y) * 1.4 else { return }
            onChange?(offset.x < 0 ? 1 : -1)
        }
    }
}

// MARK: - Hoja de elección de plato

struct SlotPickerSheet: View {
    let day: Int
    let meal: String
    let weekKey: String

    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var creating = false
    @State private var newSelection: Dish?

    private var menu: WeekMenu { store.resolved(weekKey).menu }
    private var currentSlot: Slot? { menu.slots.first { $0.day == day && $0.meal == meal } }

    private var suggestions: [Dish] {
        Engine.suggestions(dishes: store.dishes, menu: menu, day: day, meal: meal,
                           history: store.history, learning: store.learning)
    }

    private var filtered: [Dish] {
        let sorted = store.dishes.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        let q = TextNorm.dt(query)
        guard !q.isEmpty else { return sorted }
        return sorted.filter { TextNorm.dt($0.name).contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        specialButton(SpecialSlot.fuera, "🍽️", "Comer fuera")
                        specialButton(SpecialSlot.sobras, "🥡", "Sobras")
                        specialButton(SpecialSlot.vacio, "✕", "Vacío")
                    }
                    Button {
                        creating = true
                    } label: {
                        Label("Crear plato nuevo", systemImage: "plus.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(Color.tealScheme(scheme))
                    .accessibilityIdentifier("crear-plato-desde-selector")
                }
                if query.isEmpty && !suggestions.isEmpty {
                    Section("✨ Sugerencias para ti") {
                        ForEach(suggestions) { dish in
                            dishRow(dish)
                                .listRowBackground(Color.tealScheme(scheme).opacity(scheme == .dark ? 0.22 : 0.14))
                        }
                    }
                }
                Section(query.isEmpty ? "Todos los platos" : "Resultados") {
                    ForEach(filtered) { dish in dishRow(dish) }
                }
            }
            .searchable(text: $query, prompt: "Buscar plato")
            .sheet(isPresented: $creating, onDismiss: finishCreation) {
                DishEditorSheet(dish: Dish(id: "", name: query.trimmingCharacters(in: .whitespaces)), isNew: true) { newDish in
                    newSelection = newDish
                }
                .environmentObject(store)
            }
            .navigationTitle("\(Week.dayNames[day]) · \(meal == "comida" ? "Comida" : "Cena")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if currentSlot != nil {
                        Button("Quitar", role: .destructive) {
                            store.setSlot(nil, day: day, meal: meal, in: weekKey)
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Cerrar") { dismiss() }
                }
            }
        }
    }

    private func finishCreation() {
        guard let newSelection else { return }
        store.setSlot(newSelection.id, day: day, meal: meal, in: weekKey)
        dismiss()
    }

    private func specialButton(_ id: String, _ emoji: String, _ label: String) -> some View {
        Button {
            store.setSlot(id, day: day, meal: meal, in: weekKey)
            dismiss()
        } label: {
            VStack(spacing: 4) {
                Text(emoji).font(.title2)
                Text(label).font(.caption)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.bordered)
        .tint(Color.tealScheme(scheme))
    }

    private func dishRow(_ dish: Dish) -> some View {
        Button {
            store.setSlot(dish.id, day: day, meal: meal, in: weekKey)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Text(FunEmoji.dish(dish))
                VStack(alignment: .leading, spacing: 2) {
                    Text(dish.name).foregroundStyle(Color.ink(scheme))
                    if !dish.tags.isEmpty {
                        Text(dish.tags.joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(Color.ink2(scheme))
                    }
                }
            }
        }
    }
}
