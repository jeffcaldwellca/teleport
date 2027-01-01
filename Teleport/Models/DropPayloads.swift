import Foundation

/// What a drop carries, one value per dragged item.
///
/// Every item is asked for as soon as this is created, which has to happen
/// before the drop handler returns: once it has, the drag is over and an item
/// not yet asked for never answers. Asking for them one after another, each
/// once the last had arrived, left any drop of two or more items waiting for
/// good.
struct DropPayloads<Value> {
    private let answers: [AsyncStream<Value?>]

    /// - Parameter request: starts loading one item; calls back once, with nil
    ///   if it can't be read.
    init(_ providers: [NSItemProvider], request: (NSItemProvider, @escaping (Value?) -> Void) -> Void) {
        answers = providers.map { provider in
            let (stream, continuation) = AsyncStream.makeStream(of: Value?.self)
            request(provider) { value in
                continuation.yield(value)
                continuation.finish()
            }
            return stream
        }
    }

    /// The values, in the order of the items, once all have arrived. Items
    /// that couldn't be read are left out. Call once.
    func values() async -> [Value] {
        var values: [Value] = []
        for answer in answers {
            for await value in answer {
                if let value { values.append(value) }
            }
        }
        return values
    }
}
