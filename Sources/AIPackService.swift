import AppKit
import CoreGraphics
import Foundation
import TelemetryDeck

// MARK: - LoopSearch AI Pack  (v2.0)
// 5 new features: Ask Anything · Find Font · Find Color Palette · Code Detective · Screenshot→Markdown

// MARK: - Result types

struct ColorPaletteResult: Sendable {
    struct Swatch: Sendable {
        let hex: String
        let name: String
        let rgb: (r: Int, g: Int, b: Int)
    }
    let swatches: [Swatch]        // up to 6
    let dominantHex: String
    let description: String
}

struct FontDetectionResult: Sendable {
    let primaryFont: String
    let style: String             // e.g. "Bold Italic"
    let category: String          // e.g. "Sans-serif"
    let alternatives: [String]
    let googleFontsURL: URL?
    let confidence: String        // "High / Medium / Low"
}

struct CodeDetectionResult: Sendable {
    let language: String
    let confidence: String
    let explanation: String
    let possibleBugs: [String]
    let suggestedFix: String?
    let complexity: String        // e.g. "O(n)"
}

struct MarkdownResult: Sendable {
    let markdown: String
    let elementCount: Int         // number of detected elements (headings, tables, etc.)
}

// MARK: - AI Pack Service

enum AIPackService {

    // MARK: Shared Gemini caller (larger token budget for AI Pack)

    private static func callGemini(
        image: CGImage,
        prompt: String,
        apiKey: String,
        maxTokens: Int = 512,
        temperature: Double = 0.0
    ) async -> String? {
        let rep = NSBitmapImageRep(cgImage: image)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            return nil
        }
        let base64 = jpegData.base64EncodedString()
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent?key=\(apiKey)") else {
            return nil
        }
        let payload: [String: Any] = [
            "contents": [[
                "parts": [
                    ["text": prompt],
                    ["inline_data": ["mime_type": "image/jpeg", "data": base64]]
                ]
            ]],
            "generationConfig": [
                "maxOutputTokens": maxTokens,
                "temperature": temperature
            ]
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 20
        req.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = json["candidates"] as? [[String: Any]],
                  let content = candidates.first?["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String else { return nil }
            TelemetryDeck.signal("AI.executed")
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
    }

    // MARK: - 1. Ask Anything (follow-up conversation on a capture)

    /// Ask any free-form question about the captured image.
    /// Uses OCR text + image for grounded answers.
    static func askAnything(
        image: CGImage,
        question: String,
        ocrContext: String,
        apiKey: String
    ) async -> String {
        let context = ocrContext.isEmpty ? "" : "\nScreen text context: \(ocrContext)"
        let prompt = """
        You are LoopSearch AI. The user selected a region of their Mac screen and is asking a question about it.
        Answer accurately and concisely (2–4 sentences max). Use only information visible in the image or the OCR context.
        Never invent facts. If you cannot determine the answer from the image, say so clearly.\(context)

        User question: \(question)
        """
        if let answer = await callGemini(image: image, prompt: prompt, apiKey: apiKey, maxTokens: 300) {
            return answer
        }
        return "Couldn't answer — check your Gemini API key in Settings."
    }

    // MARK: - 2. Find This Font

    static func detectFont(image: CGImage, apiKey: String) async -> FontDetectionResult {
        let prompt = """
        Identify the font(s) in this image. Respond ONLY in this exact JSON format with no markdown:
        {
          "primary": "Font Name",
          "style": "Regular",
          "category": "Sans-serif",
          "alternatives": ["Alt1", "Alt2", "Alt3"],
          "google_fonts_slug": "font-name-slug-or-empty",
          "confidence": "High"
        }
        Rules:
        - primary: Most prominent font name. Use industry-standard name.
        - style: weight and style (Regular / Bold / Italic / Bold Italic / Light etc.)
        - category: Serif / Sans-serif / Monospace / Display / Handwriting / Symbol
        - alternatives: Up to 3 visually similar free alternatives
        - google_fonts_slug: lowercase hyphenated slug for fonts.google.com/specimen/ or empty string
        - confidence: High / Medium / Low
        If no text is visible, set primary to "No text detected" and confidence to "Low".
        """
        guard let raw = await callGemini(image: image, prompt: prompt, apiKey: apiKey, maxTokens: 200) else {
            return FontDetectionResult(primaryFont: "Detection failed", style: "", category: "", alternatives: [], googleFontsURL: nil, confidence: "Low")
        }
        // Parse JSON
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return FontDetectionResult(primaryFont: raw, style: "", category: "", alternatives: [], googleFontsURL: nil, confidence: "Low")
        }
        let primary = json["primary"] as? String ?? "Unknown"
        let style = json["style"] as? String ?? ""
        let category = json["category"] as? String ?? ""
        let alternatives = json["alternatives"] as? [String] ?? []
        let confidence = json["confidence"] as? String ?? "Low"
        var gfURL: URL? = nil
        if let slug = json["google_fonts_slug"] as? String, !slug.isEmpty {
            gfURL = URL(string: "https://fonts.google.com/specimen/\(slug)")
        }
        return FontDetectionResult(
            primaryFont: primary,
            style: style,
            category: category,
            alternatives: alternatives,
            googleFontsURL: gfURL,
            confidence: confidence
        )
    }

    // MARK: - 3. Find This Color + Palette

    static func extractColorPalette(image: CGImage, ocrContext: String, apiKey: String) async -> ColorPaletteResult {
        let prompt = """
        Extract the color palette from this image. Respond ONLY in this exact JSON (no markdown):
        {
          "swatches": [
            {"hex": "#RRGGBB", "name": "Color Name", "r": 0, "g": 0, "b": 0},
            ...
          ],
          "dominant": "#RRGGBB",
          "description": "Brief palette description (e.g. Warm earthy tones)"
        }
        Rules:
        - Extract up to 6 most visually prominent/distinct colors
        - hex must be uppercase #RRGGBB format
        - name: descriptive color name (e.g. "Sky Blue", "Deep Forest Green")
        - r,g,b: 0-255 integer values
        - dominant: the single most dominant color
        - description: 5-10 words describing the palette mood/style
        """
        guard let raw = await callGemini(image: image, prompt: prompt, apiKey: apiKey, maxTokens: 400) else {
            return ColorPaletteResult(swatches: [], dominantHex: "", description: "Could not extract palette")
        }
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ColorPaletteResult(swatches: [], dominantHex: "", description: raw)
        }
        let dominant = json["dominant"] as? String ?? ""
        let description = json["description"] as? String ?? ""
        let rawSwatches = json["swatches"] as? [[String: Any]] ?? []
        let swatches = rawSwatches.compactMap { s -> ColorPaletteResult.Swatch? in
            guard let hex = s["hex"] as? String else { return nil }
            let name = s["name"] as? String ?? hex
            let r = s["r"] as? Int ?? 0
            let g = s["g"] as? Int ?? 0
            let b = s["b"] as? Int ?? 0
            return ColorPaletteResult.Swatch(hex: hex, name: name, rgb: (r, g, b))
        }
        return ColorPaletteResult(swatches: swatches, dominantHex: dominant, description: description)
    }

    // MARK: - 4. Code Detective

    static func detectCode(image: CGImage, ocrText: String, apiKey: String) async -> CodeDetectionResult {
        let codeContext = ocrText.isEmpty ? "" : "\nOCR extracted text:\n\(ocrText)"
        let prompt = """
        You are a code analysis expert. Analyze this screenshot of code.\(codeContext)
        Respond ONLY in this exact JSON (no markdown):
        {
          "language": "Language Name",
          "confidence": "High",
          "explanation": "Brief explanation of what this code does (2-3 sentences)",
          "bugs": ["Bug or issue 1", "Bug or issue 2"],
          "suggested_fix": "One-line fix suggestion or empty string",
          "complexity": "O(n)"
        }
        Rules:
        - language: specific language (Python 3, TypeScript, Swift 5, SQL, etc.) or "Not code" if no code visible
        - confidence: High / Medium / Low
        - explanation: what the code does, concisely
        - bugs: list 0-3 actual bugs/issues/improvements. Empty array [] if none found.
        - suggested_fix: most important fix as a short code snippet or description, empty string if none
        - complexity: time complexity if determinable, else "Unknown"
        """
        guard let raw = await callGemini(image: image, prompt: prompt, apiKey: apiKey, ocrContext: ocrText, maxTokens: 400) else {
            return CodeDetectionResult(language: "Detection failed", confidence: "Low", explanation: "Could not analyze code — check your Gemini API key.", possibleBugs: [], suggestedFix: nil, complexity: "")
        }
        let cleaned = raw
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = cleaned.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return CodeDetectionResult(language: "Unknown", confidence: "Low", explanation: raw, possibleBugs: [], suggestedFix: nil, complexity: "")
        }
        return CodeDetectionResult(
            language: json["language"] as? String ?? "Unknown",
            confidence: json["confidence"] as? String ?? "Low",
            explanation: json["explanation"] as? String ?? "",
            possibleBugs: json["bugs"] as? [String] ?? [],
            suggestedFix: (json["suggested_fix"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            complexity: json["complexity"] as? String ?? ""
        )
    }

    // MARK: - 5. Screenshot → Markdown

    static func convertToMarkdown(image: CGImage, ocrText: String, apiKey: String) async -> MarkdownResult {
        let context = ocrText.isEmpty ? "" : "\nOCR text for reference:\n\(ocrText)"
        let prompt = """
        Convert the content visible in this screenshot to clean, well-structured Markdown.\(context)
        Rules:
        - Preserve headings (use #/##/###)
        - Convert tables to Markdown table syntax
        - Convert lists to - or 1. syntax
        - Convert code blocks to ```language fenced blocks
        - Preserve bold/italic if visible
        - Remove decorative elements, borders, UI chrome
        - Start your response DIRECTLY with the markdown content (no intro text, no "Here is...")
        - End with: <!-- elements: N --> where N is the count of distinct markdown elements (headings + tables + lists + code blocks)
        """
        guard let raw = await callGemini(image: image, prompt: prompt, apiKey: apiKey, maxTokens: 800, temperature: 0.1) else {
            return MarkdownResult(markdown: ocrText.isEmpty ? "No content detected." : ocrText, elementCount: 0)
        }
        // Extract element count from comment
        var elementCount = 0
        var markdown = raw
        if let range = raw.range(of: "<!-- elements:") {
            let commentPart = String(raw[range.lowerBound...])
            if let numStr = commentPart.components(separatedBy: ":").last?.components(separatedBy: ">").first?.trimmingCharacters(in: .whitespacesAndNewlines),
               let n = Int(numStr) {
                elementCount = n
            }
            markdown = String(raw[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return MarkdownResult(markdown: markdown, elementCount: elementCount)
    }
}

// MARK: - callGemini overload accepting ocrContext label (Code Detective)

private extension AIPackService {
    // Bridge: same callGemini but with explicit ocrContext parameter name
    static func callGemini(
        image: CGImage,
        prompt: String,
        apiKey: String,
        ocrContext _: String,     // unused — context is baked into prompt already
        maxTokens: Int = 512,
        temperature: Double = 0.0
    ) async -> String? {
        await callGemini(image: image, prompt: prompt, apiKey: apiKey, maxTokens: maxTokens, temperature: temperature)
    }
}

// MARK: - AI Pack Panel State (drives the new panel section)

@MainActor
final class AIPackPanelState: ObservableObject {

    enum ActiveFeature {
        case none
        case askAnything
        case font
        case colorPalette
        case codeDetective
        case markdown
    }

    var activeFeature: ActiveFeature = .none
    var isLoading = false
    var resultText = ""
    var fontResult: FontDetectionResult?
    var paletteResult: ColorPaletteResult?
    var codeResult: CodeDetectionResult?
    var markdownResult: MarkdownResult?
    var errorMessage: String?

    private var currentTask: Task<Void, Never>?

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
        isLoading = false
    }

    func runFeature(
        _ feature: ActiveFeature,
        image: CGImage,
        ocrText: String,
        apiKey: String,
        onUpdate: @escaping @MainActor () -> Void
    ) {
        cancel()
        activeFeature = feature
        isLoading = true
        errorMessage = nil
        resultText = ""
        fontResult = nil
        paletteResult = nil
        codeResult = nil
        markdownResult = nil
        onUpdate()

        currentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            switch feature {
            case .askAnything:
                break // ask anything is driven by user typing; use runAskAnything(question:...)
            case .font:
                let result = await AIPackService.detectFont(image: image, apiKey: apiKey)
                guard !Task.isCancelled else { return }
                self.fontResult = result
                self.resultText = result.primaryFont
            case .colorPalette:
                let result = await AIPackService.extractColorPalette(image: image, ocrContext: ocrText, apiKey: apiKey)
                guard !Task.isCancelled else { return }
                self.paletteResult = result
                self.resultText = result.description
            case .codeDetective:
                let result = await AIPackService.detectCode(image: image, ocrText: ocrText, apiKey: apiKey)
                guard !Task.isCancelled else { return }
                self.codeResult = result
                self.resultText = result.explanation
            case .markdown:
                let result = await AIPackService.convertToMarkdown(image: image, ocrText: ocrText, apiKey: apiKey)
                guard !Task.isCancelled else { return }
                self.markdownResult = result
                self.resultText = result.markdown
            case .none:
                break
            }
            if !Task.isCancelled {
                self.isLoading = false
                onUpdate()
            }
        }
    }

    func runAskAnything(
        question: String,
        image: CGImage,
        ocrText: String,
        apiKey: String,
        onUpdate: @escaping @MainActor () -> Void
    ) {
        cancel()
        activeFeature = .askAnything
        isLoading = true
        errorMessage = nil
        resultText = ""
        onUpdate()

        currentTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let answer = await AIPackService.askAnything(
                image: image,
                question: question,
                ocrContext: ocrText,
                apiKey: apiKey
            )
            guard !Task.isCancelled else { return }
            self.resultText = answer
            self.isLoading = false
            onUpdate()
        }
    }
}
