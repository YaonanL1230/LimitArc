import Foundation

func runProviderStatusChecks() {
    let okJSON = """
    {"status":{"indicator":"none","description":"All Systems Operational"},"incidents":[]}
    """
    let ok = ProviderStatusParser.parseOpenAISummary(Data(okJSON.utf8))
    assert(ok != nil && !ok!.hasIssue && ok!.severity == .operational)

    let degradedJSON = """
    {
      "status":{"indicator":"major","description":"Partial System Outage"},
      "incidents":[{"name":"Elevated error rates on Codex API","status":"investigating"}]
    }
    """
    let degraded = ProviderStatusParser.parseOpenAISummary(Data(degradedJSON.utf8))
    assert(degraded != nil && degraded!.hasIssue && degraded!.severity == .major)
    assert(degraded!.summary == "Elevated error rates on Codex API")

    let googleOKJSON = """
    [
      {"service_name":"Cloud Storage","external_desc":"Unrelated outage","severity":"high","end":null},
      {"service_name":"Vertex AI","external_desc":"Past Gemini issue","severity":"medium","end":"2026-10-01T00:00:00Z"}
    ]
    """
    let gOK = ProviderStatusParser.parseGoogleIncidents(Data(googleOKJSON.utf8))
    assert(gOK != nil && !gOK!.hasIssue, "Unrelated or resolved Google incidents must not trigger alert")

    let googleOutageJSON = """
    [
      {"service_name":"Vertex AI","external_desc":"Gemini API elevated latency","severity":"high","end":null}
    ]
    """
    let gDown = ProviderStatusParser.parseGoogleIncidents(Data(googleOutageJSON.utf8))
    assert(gDown != nil && gDown!.hasIssue && gDown!.severity == .major)
    assert(gDown!.summary.contains("Gemini API elevated latency"))

    assert(ProviderStatusParser.parseOpenAISummary(Data("not json".utf8)) == nil)
    assert(ProviderStatusParser.parseGoogleIncidents(Data("{}".utf8)) == nil)

    print("Provider status checks passed: OpenAI summary, Google AI incident filtering, and malformed JSON safety.")
}

@main enum ProviderStatusCheckRunner {
    static func main() {
        runProviderStatusChecks()
    }
}
