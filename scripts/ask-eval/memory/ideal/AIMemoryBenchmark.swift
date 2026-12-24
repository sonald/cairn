#if JOURNEY_EVAL
import Foundation

extension AIMemory {
    /// Benchmark build only: keeps `answer` as if `question` had just got it, with all the code it cites.
    package func keep(question: String, answer: String, in snapshot: AISnapshot) throws -> (cites: Int, standing: String) {
        var cites: [Cite] = []
        for match in AIAnswerCheck.citation.matches(in: answer, range: NSRange(location: 0, length: (answer as NSString).length)) {
            guard let cite = try? Self.cite((answer as NSString).substring(with: match.range), in: snapshot),
                  !cites.contains(where: { $0.place == cite.place }) else { continue }
            cites.append(cite)
        }
        let id = Self.newID("t")
        try append(.init(id: id, by: .model, .turn(.init(
            conversation: id, question: question, selection: nil, answer: answer, cites: cites, steps: [],
            at: .current(in: snapshot), model: "gpt-6.2-sol", input: 0, output: 0, seconds: 0))))
        var check = AIMemoryCheck(snapshot)
        return (cites.count, check.standing(of: cites).rawValue)
    }
}
#endif
