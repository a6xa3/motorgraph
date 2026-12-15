import Foundation

/// The last check before any command reaches a scanner. It knows the adapter setup and the
/// read services this app uses, optionally with an ELM line count. Anything else stays here,
/// except one "clear codes" request for each permission the owner gives.
struct CommandGate {
    private static let readOnly = #/AT(I|WS|E0|L0|S[01]|H1|SP6|CAF1|AT[01]|ST(FF|64)|SH(7[0-9A-F]{2}|2[45][0-9A-F])|FCSH7[0-9A-F]{2}|FCSD30000A|FCSM[01]|PBC001|(CRA|CF|CM)[0-7][0-9A-F]{2})|((01|02|06|09)([0-9A-F]{2})*|03|07|0A)( [1-9A-F])?|1AB0|1902FF|22(1940|1154|500[5-8])/#
    /// After ATCAF0, or in protocol B, the adapter sends bytes as they are: an ordinary "0104" becomes a frame that
    /// clears codes. So this mode knows a few exact frames, and after it the connection is good for nothing but a reset.
    private static let rawFrames = #/AT(WS|TPB|BI|CAF0|CFC0|D0|AT0|ST(FF|12)|SH(200|2[45][0-9A-F]|[347][0-9A-F]{2})|(CRA|CF|CM)[0-7][0-9A-F]{2})|03A9815A00000000/#
    /// VW TP 2.0: open a channel, agree on timing, two read requests, a receipt, close.
    private static let channelFrames = #/[0-9A-F]{2}C00010000301|A00F8AFF4AFF|1[0-9A-F]000(3220600|41802FF00)|B[0-9A-F]|A8/#

    private var mayClear = false
    private var raw = false
    private var closed = false
    private var header = "7DF"

    mutating func allowClearOnce() { mayClear = true }

    mutating func check(_ command: String) throws {
        if command == "ATCAF0" || command == "ATTPB" { raw = true }
        // A permission to clear is for the engine, not for the body or airbag module asked a moment ago.
        if command == "04", mayClear, !raw, header == "7DF" || header == "7E0" {
            mayClear = false
            return
        }
        guard !closed || command == "ATWS",
              raw ? command.wholeMatch(of: Self.rawFrames) != nil || command.wholeMatch(of: Self.channelFrames) != nil
                  : command.wholeMatch(of: Self.readOnly) != nil else {
            throw OBDIssue("Команда отклонена: \(command). Моторограф передаёт сканеру только команды чтения.")
        }
        if command == "ATWS" {
            header = "7DF"
            closed = raw
        } else if command.hasPrefix("ATSH") { header = String(command.suffix(3)) }
    }
}
