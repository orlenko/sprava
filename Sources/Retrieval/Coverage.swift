import Foundation

/// What the index holds of one document, so a search can say what it did not cover (docs/conversation.md §9.2, §17.6).
public struct DocumentCoverage: Sendable, Equatable, Codable {
    public struct PageProblem: Sendable, Equatable, Codable {
        public let page: Int
        public let reason: String
    }

    /// The document's id, as text.
    public var document: String
    /// The revision indexed; nil when nothing could be read.
    public var revision: String?
    public var language: String?
    public var pagesRead: [Int] = []
    /// Pages whose text came from OCR: their names and numbers may need checking against the page.
    public var pagesFromOCR: [Int] = []
    /// Nil for an index made before readings were graded.
    public var pagesPoor: [Int]?
    /// Pages checked by the person, including marks with no supplied text.
    public var pagesCheckedByPerson: [Int]?
    public var pagesWithPersonText: [Int]?
    public var pagesFailed: [PageProblem] = []
    public var pagesIllegible: [Int] = []
    /// False when the reader gave the text as one block, so its passages carry no page number.
    public var pagesKnown = true
    /// Why nothing of the document is in the index.
    public var notIndexed: String?
    /// Passages past the per-document cap or the index's size cap were left out.
    public var cut = false
    /// What else the reader left out, such as a message's attachments.
    public var notes: [String] = []

    public var isComplete: Bool { notIndexed == nil && (pagesPoor ?? []).isEmpty && pagesFailed.isEmpty && pagesIllegible.isEmpty && !cut && notes.isEmpty }
}

/// What a search looked through: the honest negative of §9.2 says this, never "the documents do not say".
public struct Coverage: Sendable, Equatable {
    public struct Gap: Sendable, Equatable {
        public let path: String
        public let pages: [Int]
        public init(path: String, pages: [Int]) {
            self.path = path.utf8.count <= 4096 && BinderIndex.excluded(path) == nil ? path : "Excluded catalog document"
            self.pages = pages
        }
    }
    /// Paths come from the current catalog's typed IDs or the consented intake manifest.
    public var namedGaps: [Gap] = []
    public var documents: [DocumentCoverage] = []
    /// Documents the catalog lists that the index has not seen yet.
    public var notYetIndexed: [String] = []
    public var openItems = 0, closedItems = 0, logEntries = 0
    /// Languages of the original document passages, and of their translations.
    public var languages: [String] = []
    public var translationLanguages: [String] = []
    /// Whether the person's own lines were searched.
    public var conversation = false
    /// Intake is a separately consented search surface; a manifest must be supplied before claiming coverage.
    public var intake = false
    public var intakeManifestIndexed = false
    /// Whether the catalog was compared with the index, so `notYetIndexed` is known.
    public var catalogChecked = false

    /// The documents whose text is not wholly in the index; an empty result names them (§9.2).
    public var gaps: [DocumentCoverage] { documents.filter { !$0.isComplete || !$0.pagesKnown }.sorted { $0.document < $1.document } }

    /// Every listed document is wholly indexed: only then may an empty search say more than "no relevant passage was found" (§17.7).
    public var isExhaustive: Bool {
        catalogChecked && gaps.isEmpty && notYetIndexed.isEmpty && (!intake || intakeManifestIndexed)
    }
}

/// One passage found, and for a translation the original it translates.
public struct Hit: Sendable, Equatable {
    public let passage: Passage
    public let original: Passage?
}

public struct SearchResult: Sendable, Equatable {
    public let hits: [Hit]
    public let coverage: Coverage
}
