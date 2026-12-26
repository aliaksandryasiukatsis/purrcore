import AppKit
import PurrCoreCore
import SwiftUI
import UniformTypeIdentifiers

private enum PetPromptTarget: String, CaseIterable, Identifiable {
    case anyChat
    case localAgent

    var id: String { rawValue }
}

private struct ReplayFormatPicker: View {
    @State private var format = UTType.gif
    let select: (UTType) -> Void

    var body: some View {
        Picker(tr("Формат"), selection: $format) {
            Text("GIF").tag(UTType.gif)
            Text("PNG").tag(UTType.png)
        }
        .pickerStyle(.segmented)
        .frame(width: 230)
        .padding(8)
        .onChange(of: format) { _, value in select(value) }
    }
}

struct PetStudioView: View {
    @ObservedObject var model: AppModel
    let onClose: () -> Void

    @AppStorage(AppDefaults.appLanguage) private var appLanguage = AppLanguage.system.rawValue
    @AppStorage(AppDefaults.ignoreReduceMotion) private var ignoreReduceMotion = false
    @AppStorage(AppDefaults.animationEnabled) private var animationEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var sourceImage: CGImage?
    @State private var sourceFrames: [CGImage] = []
    @State private var sourceWasAnimated = false
    @State private var sourceFileName: String?
    @State private var options = PetImportOptions()
    @State private var processed: PetProcessedSprite?
    @State private var isLoadingSource = false
    @State private var previewOptions: PetImportOptions?
    @State private var errorMessage: String?
    @State private var isDropTargeted = false
    @State private var previewCPU: Double = 38
    @State private var promptTarget: PetPromptTarget = .anyChat
    @State private var copiedPrompt = false
    @State private var showRemovedOverlay = false
    @State private var selectionCleared = false
    @State private var exporting = false
    @State private var exportFeedback: String?
    @State private var processingTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                leftWorkspace
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                rightInspector
                    .frame(width: 292)
            }
            Divider()
            bottomBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 760, minHeight: 560)
        .id(appLanguage)
        .onChange(of: options) { _, _ in
            guard !isLoadingSource, previewOptions != options else { return }
            reprocessCurrentSource(debounce: true)
        }
        .onAppear {
            model.validatePetPhoto()
            if processingTask?.isCancelled == true {
                isLoadingSource = false
                if sourceFrames.isEmpty { processingTask = nil }
                else { reprocessCurrentSource(debounce: false) }
            }
        }
        .onDisappear {
            processingTask?.cancel()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(tr("Студия питомца"))
                .font(.system(size: 15.5, weight: .semibold))
                .fixedSize()

            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1, height: 14)

            Text(tr("Спрайтшит, GIF или обычное фото · локально на Mac"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                pasteFromClipboard()
            } label: {
                Label(tr("Вставить"), systemImage: "doc.on.clipboard")
            }
            .controlSize(.small)
            .keyboardShortcut("v", modifiers: .command)

            Button {
                chooseSourceFile()
            } label: {
                Label(tr("Открыть файл…"), systemImage: "folder")
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    private var leftWorkspace: some View {
        VStack(spacing: 12) {
            dropCanvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let processed, processed.allExtractedFrames.count >= 2, !processed.detectedSinglePhoto {
                frameFilmstripCard(processed)
                    .disabled(!canApply)
            }

            aiPromptCard
        }
        .padding(14)
    }

    private func frameFilmstripCard(_ processed: PetProcessedSprite) -> some View {
        let total = processed.allExtractedFrames.count
        let activeCount = processed.frames.count
        let displayOrder: [Int] = {
            var order = processed.activeFrameIndices
            for idx in 0..<total where !order.contains(idx) {
                order.append(idx)
            }
            return order
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(tr("Кадры · %@ из %@", String(activeCount), String(total)))
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()

                Text(tr("Нажми, чтобы выключить лишний кадр"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if processed.suggestsReordering && !options.autoOrderFrames {
                    Button {
                        options.autoOrderFrames = true
                    } label: {
                        Text(tr("Сгладить порядок (+%@%%)", String(processed.orderImprovementPercent)))
                            .font(.caption2.weight(.medium))
                    }
                    .controlSize(.mini)
                }

                if !options.excludedFrameIndices.isEmpty {
                    Button(tr("Включить все")) {
                        options.excludedFrameIndices.removeAll()
                    }
                    .controlSize(.mini)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(displayOrder.enumerated()), id: \.element) { seqPos, originalIdx in
                        let isExcluded = options.excludedFrameIndices.contains(originalIdx)
                        let frameImg = processed.allExtractedFrames[originalIdx]
                        Button {
                            toggleFrameExclusion(originalIdx, totalCount: total)
                        } label: {
                            ZStack(alignment: .topLeading) {
                                Image(nsImage: NSImage(cgImage: frameImg, size: .zero))
                                    .resizable()
                                    .interpolation(.high)
                                    .aspectRatio(contentMode: .fit)
                                    .padding(4)
                                    .opacity(isExcluded ? 0.25 : 1.0)

                                Text("\(seqPos + 1)")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(isExcluded ? .secondary : .primary)
                                    .padding(.horizontal, 3.5)
                                    .padding(.vertical, 1)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                                    .padding(3)
                            }
                            .frame(width: 62, height: 42)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(isExcluded ? 0.02 : 0.05))
                            )
                            .overlay {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(
                                        isExcluded ? Color.primary.opacity(0.08) : Color.accentColor.opacity(0.35),
                                        style: StrokeStyle(lineWidth: 1, dash: isExcluded ? [3, 2] : [])
                                    )
                            }
                        }
                        .buttonStyle(.plain)
                        .help(isExcluded ? tr("Включить кадр в цикл") : tr("Исключить кадр из цикла"))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private func toggleFrameExclusion(_ index: Int, totalCount: Int) {
        if options.excludedFrameIndices.contains(index) {
            options.excludedFrameIndices.remove(index)
        } else {
            let remaining = totalCount - options.excludedFrameIndices.count
            guard remaining > 1 else { return }
            options.excludedFrameIndices.insert(index)
        }
    }

    private var selectionMap: PetInstanceMap? {
        guard let processed, processed.detectedInstanceCount > 1, !isLoadingSource else { return nil }
        return processed.instanceMap
    }

    private var dropCanvas: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.primary.opacity(0.10),
                            style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: sourceImage == nil ? [5, 4] : [])
                        )
                }

            if let sourceImage {
                GeometryReader { proxy in
                    let pad: CGFloat = 14
                    let avail = CGSize(width: max(proxy.size.width - pad * 2, 1), height: max(proxy.size.height - pad * 2, 1))
                    let imgAspect = CGFloat(sourceImage.width) / max(CGFloat(sourceImage.height), 1)
                    let boxAspect = avail.width / max(avail.height, 1)
                    let drawSize: CGSize = imgAspect > boxAspect
                        ? CGSize(width: avail.width, height: avail.width / imgAspect)
                        : CGSize(width: avail.height * imgAspect, height: avail.height)

                    let resolvedGrid = sourceWasAnimated
                        ? (columns: 1, rows: 1)
                        : PetSpriteProcessor.resolveGrid(for: sourceImage, options: options)

                    ZStack {
                        Image(nsImage: NSImage(cgImage: sourceImage, size: .zero))
                            .resizable()
                            .interpolation(.high)
                            .frame(width: drawSize.width, height: drawSize.height)

                        if let map = selectionMap {
                            Color.clear
                                .frame(width: drawSize.width, height: drawSize.height)
                                .contentShape(Rectangle())
                                .allowsHitTesting(processingTask == nil)
                                .onTapGesture { location in
                                    let point = CGPoint(x: location.x / drawSize.width, y: location.y / drawSize.height)
                                    guard map.instance(at: point) != nil else { return }
                                    options.foregroundPoint = point
                                    showRemovedOverlay = false
                                }
                        } else if !sourceWasAnimated {
                            GridOverlay(
                                columns: resolvedGrid.columns,
                                rows: resolvedGrid.rows,
                                insetFraction: options.cellInsetFraction
                            )
                            .frame(width: drawSize.width, height: drawSize.height)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                }
                .padding(.top, selectionMap == nil ? 0 : 32)
                .overlay(alignment: .topLeading) {
                    if selectionMap != nil {
                        HStack(spacing: 8) {
                            Text(tr("Нажмите на питомца, чтобы выделить только его"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            Button(tr("Все объекты")) {
                                options.foregroundPoint = nil
                                showRemovedOverlay = false
                            }
                            .disabled(options.foregroundPoint == nil)
                            .controlSize(.small)
                        }
                        .padding(8)
                    } else if let sourceFileName {
                        Text(sourceFileName)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(8)
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(tr("Перетащи спрайтшит, GIF или фото питомца"))
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(tr("PNG, JPEG, WebP, HEIC, TIFF и анимированный GIF. Подойдёт любая сетка (4×2, 1×8, 3×3) и любой фон — PurrCore сам нарежет и вырежет."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                    HStack(spacing: 8) {
                        Button(tr("Выбрать файл…")) {
                            chooseSourceFile()
                        }
                        .controlSize(.small)
                        Button(tr("Вставить из буфера")) {
                            pasteFromClipboard()
                        }
                        .controlSize(.small)
                    }
                    .padding(.top, 2)
                }
                .padding(20)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
    }

    private var aiPromptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(tr("Инструкция для любой нейросети"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("", selection: $promptTarget) {
                    Text(tr("Любой AI-чат")).tag(PetPromptTarget.anyChat)
                    Text(tr("Агент с файлами")).tag(PetPromptTarget.localAgent)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 224)
            }

            if promptTarget == .anyChat {
                Text(tr("1) Прикрепи фото питомца в ChatGPT, Gemini, Claude или Grok и вставь задание. 2) Скопируй или скачай картинку (4×2 или 1×8, любой фон). 3) Нажми «Вставить» (⌘V) или перетащи файл выше."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(tr("Для Codex, Claude Code и других локальных агентов: выбери фото-референс, скопируй задание с путём к файлу и перетащи готовый лист сюда."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if promptTarget == .localAgent, let error = model.petAssets.photoError {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                if promptTarget == .localAgent {
                    Button(!model.petAssets.hasPhoto ? tr("Выбрать фото-референс…") : tr("Заменить фото…")) {
                        chooseReferencePhoto()
                    }
                    .controlSize(.small)
                }

                Button {
                    copyPrompt()
                } label: {
                    if copiedPrompt {
                        Label(tr("Скопировано"), systemImage: "checkmark")
                    } else {
                        Label(tr("Скопировать задание"), systemImage: "doc.on.doc")
                    }
                }
                .controlSize(.small)
                .disabled(promptTarget == .localAgent && !model.petAssets.hasPhoto)

                Spacer()
            }
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var rightInspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                livePreviewSection

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text(tr("НАРЕЗКА И ФОН"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    if !sourceWasAnimated {
                        let isSingleInterpretation =
                            options.gridPreset == .singlePhotoAnimated ||
                            options.gridPreset == .singlePhotoStatic ||
                            (options.gridPreset == .auto && processed?.detectedSinglePhoto == true)

                        HStack(spacing: 4) {
                            Button {
                                options.gridPreset = .singlePhotoAnimated
                            } label: {
                                Text(tr("Одно фото"))
                                    .font(.system(size: 11, weight: isSingleInterpretation ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .background(
                                        isSingleInterpretation ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)

                            Button {
                                options.gridPreset = .grid4x2
                            } label: {
                                Text(tr("Лист кадров"))
                                    .font(.system(size: 11, weight: !isSingleInterpretation ? .semibold : .regular))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .background(
                                        !isSingleInterpretation ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.04),
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        Picker(tr("Сетка"), selection: $options.gridPreset) {
                            Text(tr("Авто")).tag(PetGridPreset.auto)
                            Text("4 × 2 (8)").tag(PetGridPreset.grid4x2)
                            Text("1 × 8").tag(PetGridPreset.strip8x1)
                            Text("2 × 4 (8)").tag(PetGridPreset.grid2x4)
                            Text("3 × 2 (6)").tag(PetGridPreset.grid3x2)
                            Text("1 × 6").tag(PetGridPreset.strip6x1)
                            Text("1 × 4").tag(PetGridPreset.strip4x1)
                            Text("2 × 2 (4)").tag(PetGridPreset.grid2x2)
                            Text("3 × 3 (9)").tag(PetGridPreset.grid3x3)
                            Text("4 × 4 (16)").tag(PetGridPreset.grid4x4)
                            Divider()
                            Text(tr("1 фото → мягкий бег")).tag(PetGridPreset.singlePhotoAnimated)
                            Text(tr("1 фото → стикер")).tag(PetGridPreset.singlePhotoStatic)
                            Divider()
                            Text(tr("Своя сетка…")).tag(PetGridPreset.custom)
                        }
                        .controlSize(.small)

                        if options.gridPreset == .custom {
                            HStack(spacing: 12) {
                                Stepper(value: $options.customColumns, in: 1...12) {
                                    Text(tr("Столбцы: %@", String(options.customColumns)))
                                        .font(.caption)
                                        .monospacedDigit()
                                }
                                Stepper(value: $options.customRows, in: 1...6) {
                                    Text(tr("Строки: %@", String(options.customRows)))
                                        .font(.caption)
                                        .monospacedDigit()
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    Picker(tr("Фон"), selection: $options.backgroundMode) {
                        Text(tr("Авто")).tag(PetBackgroundRemovalMode.auto)
                        Text(tr("Убрать от краёв")).tag(PetBackgroundRemovalMode.solidBorder)
                        Text(tr("Нейросеть macOS (Vision)")).tag(PetBackgroundRemovalMode.visionSubject)
                        Text(tr("Не трогать")).tag(PetBackgroundRemovalMode.none)
                    }
                    .controlSize(.small)

                    if options.backgroundMode == .auto || options.backgroundMode == .solidBorder {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(tr("Допуск фона"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int((options.backgroundTolerance * 100).rounded()))%")
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                            }
                            Slider(value: $options.backgroundTolerance, in: 0.04...0.40, step: 0.01)
                                .controlSize(.small)
                        }
                    }

                    if !sourceWasAnimated {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(tr("Обрезка краёв ячейки"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int((options.cellInsetFraction * 100).rounded()))%")
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                            }
                            Slider(value: $options.cellInsetFraction, in: 0.0...0.20, step: 0.01)
                                .controlSize(.small)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text(tr("СТАБИЛИЗАЦИЯ"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Toggle(tr("Стабилизировать корпус"), isOn: $options.alignFrames)
                        .font(.callout)
                        .controlSize(.small)

                    Toggle(tr("Выравнивать масштаб"), isOn: $options.equalizeScale)
                        .font(.callout)
                        .controlSize(.small)
                        .disabled(!options.alignFrames)

                    if !sourceWasAnimated {
                        Toggle(isOn: $options.autoOrderFrames) {
                            HStack(spacing: 5) {
                                Text(tr("Плавный порядок кадров"))
                                if let processed, processed.suggestsReordering {
                                    Text("+\(processed.orderImprovementPercent)%")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.accentColor)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                                }
                            }
                        }
                        .font(.callout)
                        .controlSize(.small)
                    }

                    Toggle(tr("Отразить вправо"), isOn: $options.flipHorizontally)
                        .font(.callout)
                        .controlSize(.small)

                    Toggle(tr("Пропускать пустые кадры"), isOn: $options.skipEmptyTrailingFrames)
                        .font(.callout)
                        .controlSize(.small)
                }

                if let errorMessage = errorMessage ?? model.petAssets.animationError {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
        }
    }

    private var livePreviewSection: some View {
        let previewFrames = processed?.frames ?? model.petAnimation
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tr("ПРЕДПРОСМОТР"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if processingTask != nil {
                    ProgressView().controlSize(.mini)
                } else if let processed {
                    Text(tr("%@ кадр. · %@×%@", String(processed.frames.count), String(processed.columns), String(processed.rows)))
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            if selectionCleared {
                Text(tr("Выделение сброшено. Проверьте предпросмотр перед применением."))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                menuBarPreviewChip(frames: previewFrames, dark: false)
                menuBarPreviewChip(frames: previewFrames, dark: true)
            }

            HStack {
                Spacer()
                if showRemovedOverlay, let overlay = processed?.removedOverlayImage {
                    Image(nsImage: NSImage(cgImage: overlay, size: NSSize(width: overlay.width, height: overlay.height)))
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(height: 64)
                } else {
                    let bigSlot = CatAsset.slotSize(for: previewFrames, height: 48)
                    AnimatedPetView(
                        cpuPercent: previewCPU,
                        motion: previewMotion(for: previewFrames),
                        customFrames: previewFrames
                    )
                    .frame(width: min(bigSlot.width, 136), height: bigSlot.height)
                }
                Spacer()
            }
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            }

            if processed?.removedOverlayImage != nil || processed?.backgroundGuardTriggered == true {
                HStack(spacing: 8) {
                    if processed?.removedOverlayImage != nil {
                        Toggle(tr("Что исчезло?"), isOn: $showRemovedOverlay)
                            .toggleStyle(.checkbox)
                            .controlSize(.small)
                            .font(.caption)
                    }
                    Spacer()
                    if options.backgroundMode != .none {
                        Button(tr("Вернуть фон")) {
                            options.backgroundMode = .none
                            showRemovedOverlay = false
                        }
                        .controlSize(.mini)
                    }
                }
            }

            if processed?.backgroundGuardTriggered == true {
                Text(tr("Фон совпал с окрасом — проверь маску или выбери «Vision» / «Не трогать»."))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Text(tr("Тест темпа"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $previewCPU, in: 10...95, step: 5)
                    .controlSize(.small)
                Text("\(Int(previewCPU.rounded()))%")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
            }
        }
    }

    private func previewMotion(for frames: [CGImage]?) -> PetMotionState {
        CatSpeedPolicy.motionState(animationEnabled: animationEnabled, reduceMotion: reduceMotion,
            ignoreReduceMotion: ignoreReduceMotion, isResting: false,
            frameCount: frames?.count ?? CatAnimationConfig.frameCount)
    }

    private func menuBarPreviewChip(frames: [CGImage]?, dark: Bool) -> some View {
        let slot = CatAsset.slotSize(for: frames, height: 24)
        return HStack(spacing: 4) {
            AnimatedPetView(
                cpuPercent: previewCPU,
                motion: previewMotion(for: frames),
                customFrames: frames
            )
            .frame(width: slot.width, height: slot.height)
            Text("\(Int(previewCPU.rounded()))%")
                .font(Font(AppFonts.statusItemButton))
                .monospacedDigit()
                .foregroundStyle(dark ? .white : .black)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(dark ? Color(white: 0.14) : Color(white: 0.94))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        }
    }

    private var canApply: Bool {
        processed != nil && processingTask == nil && previewOptions == options && !model.importingPetAsset
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            if model.petAnimation != nil {
                Button(tr("Вернуть бегущую кошку")) {
                    model.resetPetAnimation()
                }
                .controlSize(.small)
            }
            Button {
                Task { await shareRunCard() }
            } label: {
                Label(exportFeedback ?? tr("Поделиться забегом…"), systemImage: "square.and.arrow.up")
            }
            .controlSize(.small)
            .disabled(exporting)
            .help(tr("Сохранить активного питомца и график CPU за минуту в GIF или PNG"))
            Spacer()
            Button(tr("Отмена"), action: onClose)
                .keyboardShortcut(.cancelAction)
            Button(tr("Применить питомца")) {
                applyPet()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!canApply)
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    // MARK: - Actions

    @MainActor
    private func shareRunCard() async {
        guard !exporting, let window = NSApp.keyWindow else { return }
        exporting = true
        defer { exporting = false }
        let panel = NSSavePanel()
        panel.title = tr("Открытка забега")
        panel.allowedContentTypes = [.gif]
        panel.nameFieldStringValue = "PurrCore.gif"
        panel.isExtensionHidden = false
        panel.accessoryView = NSHostingView(rootView: ReplayFormatPicker { [weak panel] format in
            guard let panel, let ext = format.preferredFilenameExtension else { return }
            let name = panel.nameFieldStringValue as NSString
            panel.allowedContentTypes = [format]
            panel.nameFieldStringValue = name.deletingPathExtension + "." + ext
        })
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url,
              let format = panel.allowedContentTypes.first else { return }

        exportFeedback = tr("Сохранение…")
        let custom = model.petAnimation
        let points = model.petReplayPoints
        do {
            try await Task.detached(priority: .userInitiated) {
                try autoreleasepool {
                    let frames = custom ?? (0..<CatAnimationConfig.frameCount).compactMap {
                        CatAsset.thumbnail(frame: $0, maxPixelSize: 180)
                    }
                    let data = try PetReplayExporter.data(format: format, frames: frames, livePoints: points)
                    try data.write(to: url, options: .atomic)
                }
            }.value
            exportFeedback = tr("Открытка сохранена")
        } catch {
            exportFeedback = tr("Не удалось сохранить открытку")
        }
        try? await Task.sleep(for: .seconds(3))
        exportFeedback = nil
    }

    private func chooseSourceFile() {
        let panel = NSOpenPanel()
        panel.title = tr("Выбрать спрайтшит, GIF или фото питомца")
        panel.message = tr("Поддерживаются PNG, JPEG, WebP, HEIC, TIFF и анимированный GIF до 20 МБ.")
        panel.allowedContentTypes = [.image, .gif]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            loadFromURL(url)
        }
    }

    private func chooseReferencePhoto() {
        let panel = NSOpenPanel()
        panel.title = tr("Фото твоего питомца")
        panel.message = tr("Выбери изображение до 20 МБ. Фото не отправляется в интернет.")
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            model.importPetPhoto(from: url)
        }
    }

    private func pasteFromClipboard() {
        let pasteboard = NSPasteboard.general
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let first = urls.first
        {
            loadFromURL(first)
            return
        }

        let imageTypes: [NSPasteboard.PasteboardType] = [
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            .png,
            .tiff,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier)
        ]
        for type in imageTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                loadFromData(data, label: tr("Буфер обмена"))
                return
            }
        }
        let hasWebLinkOrHTML =
            pasteboard.string(forType: .URL) != nil ||
            pasteboard.string(forType: .html) != nil ||
            (pasteboard.string(forType: .string)?.hasPrefix("http") == true)
        if hasWebLinkOrHTML {
            errorMessage = tr("В буфере ссылка из браузера, а не картинка. Нажми ПКМ по картинке → «Скопировать изображение» или сохрани файл.")
        } else {
            errorMessage = tr("В буфере обмена нет изображения. Скопируй картинку из чата ИИ и нажми «Вставить».")
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL?
                    if let data = item as? Data {
                        url = URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        url = item as? URL
                    }
                    guard let url else { return }
                    Task { @MainActor in
                        loadFromURL(url)
                    }
                }
                return true
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        loadFromData(data, label: tr("Перетащенное изображение"))
                    }
                }
                return true
            }
        }
        return false
    }

    private func loadFromURL(_ url: URL) {
        loadSource(label: url.lastPathComponent) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try PetSpriteProcessor.loadSourceImage(from: url)
        }
    }

    private func loadFromData(_ data: Data, label: String) {
        loadSource(label: label) { try PetSpriteProcessor.loadSourceImage(from: data) }
    }

    private func loadSource(label: String, decode: @escaping @Sendable () throws -> (frames: [CGImage], isAnimated: Bool)) {
        errorMessage = nil
        isLoadingSource = true
        previewOptions = nil
        let previous = processingTask
        previous?.cancel()
        processingTask = Task(priority: .userInitiated) { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                async let decoding = decode()
                let loaded = try await decoding
                try Task.checkCancellation()
                let switchedAnimationKind = sourceWasAnimated != loaded.isAnimated
                sourceFrames = loaded.frames
                sourceImage = loaded.frames.first
                sourceWasAnimated = loaded.isAnimated
                sourceFileName = label
                processed = nil
                selectionCleared = false
                showRemovedOverlay = false
                options.foregroundPoint = nil
                options.excludedFrameIndices = []
                options.autoOrderFrames = false
                if switchedAnimationKind {
                    options.gridPreset = .auto
                }
                isLoadingSource = false
                processingTask = nil
                reprocessCurrentSource(debounce: false)
            } catch {
                guard !Task.isCancelled else { return }
                isLoadingSource = false
                processingTask = nil
                errorMessage = tr(error.localizedDescription)
            }
        }
    }

    private func reprocessCurrentSource(debounce: Bool) {
        guard !sourceFrames.isEmpty else { return }
        let frames = sourceFrames
        let animated = sourceWasAnimated
        let currentOptions = options
        previewOptions = currentOptions
        errorMessage = nil
        // A cancelled render can still be inside ImageIO/Vision. Wait for it before starting
        // another, and use a structured child so cancellation reaches the frame loops.
        let previous = processingTask
        previous?.cancel()
        processingTask = Task(priority: .userInitiated) { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                if debounce { try await Task.sleep(for: .milliseconds(100)) }
                async let rendering = PetSpriteProcessor.process(sourceFrames: frames, isAnimated: animated, options: currentOptions)
                let result = try await rendering
                try Task.checkCancellation()
                guard currentOptions == options else { return }
                processed = result
                selectionCleared = false
                if let point = currentOptions.foregroundPoint, result.instanceMap?.instance(at: point) == nil {
                    // The crop or segmentation changed. The rendered result contains all objects.
                    options.foregroundPoint = nil
                    previewOptions = options
                    selectionCleared = true
                }
                processingTask = nil
            } catch {
                guard !Task.isCancelled else { return }
                previewOptions = nil
                processingTask = nil
                errorMessage = tr(error.localizedDescription)
            }
        }
    }

    private func copyPrompt() {
        let prompt: String?
        switch promptTarget {
        case .anyChat:
            prompt = model.universalChatPetPrompt
        case .localAgent:
            prompt = model.petGenerationPrompt
        }
        guard let prompt else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(prompt, forType: .string) {
            copiedPrompt = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                copiedPrompt = false
            }
        }
    }

    private func applyPet() {
        guard canApply, let processed else { return }
        Task { @MainActor in
            do {
                try await model.applyProcessedPet(processed)
                onClose()
            } catch {
                errorMessage = tr(error.localizedDescription)
            }
        }
    }
}

private struct GridOverlay: View {
    let columns: Int
    let rows: Int
    let insetFraction: Double

    private var safeColumns: Int { max(columns, 1) }
    private var safeRows: Int { max(rows, 1) }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let cellW = size.width / CGFloat(safeColumns)
            let cellH = size.height / CGFloat(safeRows)

            ZStack(alignment: .topLeading) {
                gridLinesPath(size: size, cellW: cellW, cellH: cellH)
                    .stroke(Color.accentColor.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

                if insetFraction > 0.005 {
                    insetBoxesPath(cellW: cellW, cellH: cellH)
                        .stroke(Color.orange.opacity(0.75), lineWidth: 1)
                }

                if safeColumns * safeRows > 1 {
                    cellLabels(cellW: cellW, cellH: cellH)
                }
            }
            .overlay {
                Rectangle()
                    .stroke(Color.accentColor.opacity(0.7), lineWidth: 1)
            }
        }
        .allowsHitTesting(false)
    }

    private func gridLinesPath(size: CGSize, cellW: CGFloat, cellH: CGFloat) -> Path {
        Path { path in
            for c in 1..<safeColumns {
                let x = CGFloat(c) * cellW
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
            }
            for r in 1..<safeRows {
                let y = CGFloat(r) * cellH
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
            }
        }
    }

    private func insetBoxesPath(cellW: CGFloat, cellH: CGFloat) -> Path {
        let insetX = cellW * CGFloat(insetFraction)
        let insetY = cellH * CGFloat(insetFraction)
        let boxW = max(1, cellW - insetX * 2)
        let boxH = max(1, cellH - insetY * 2)
        return Path { path in
            for r in 0..<safeRows {
                for c in 0..<safeColumns {
                    let rect = CGRect(
                        x: CGFloat(c) * cellW + insetX,
                        y: CGFloat(r) * cellH + insetY,
                        width: boxW,
                        height: boxH
                    )
                    path.addRect(rect)
                }
            }
        }
    }

    @ViewBuilder
    private func cellLabels(cellW: CGFloat, cellH: CGFloat) -> some View {
        let total = safeColumns * safeRows
        ForEach(0..<total, id: \.self) { idx in
            let r = idx / safeColumns
            let c = idx % safeColumns
            Text("\(idx + 1)")
                .font(.system(size: 9, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                .offset(x: CGFloat(c) * cellW + 4, y: CGFloat(r) * cellH + 4)
        }
    }
}
