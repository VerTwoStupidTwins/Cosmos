# Hermes memory refinement backlog

Resume this work after collecting real examples from daily use. Keep personal examples out of
the repository. Reproduce failures with synthetic data and a disposable PostgreSQL database.
Keep the Rust memory service, the profile editor and the agent personality separate.

## Verified baseline

The live consolidation checkpoint advanced past an owner message. The service indexed a topic
and a durable fact. In an isolated test, a restart processed a conversation aged past the quiet
threshold. Repeating a preference left a single item, and correcting it updated the same ID.
Pi and Nabu answered both the current and historical questions correctly after restart. An
older topic tied the current item in recall score and appeared first. One successful answer
does not establish that ranking always resolves conflicting evidence correctly.

## Next experiments

1. **Classification.** Test explicit likes, requirements, temporary choices, negations and
   statements made only by the assistant. A favorite appeared as a fact. Measure the error rate
   before changing the consolidation prompt or relabeling anything.
2. **Time and corrections.** Preserve source type and update time in recall. Compare answers
   to current and historical questions when dates tie, a topic is stale or a preference is
   retracted. Test distinct but similar preferences before adjusting duplicate thresholds.
3. **Profile promotion.** Show the proposed value, evidence and any conflict alongside the
   declared value. Require owner approval, support dismissal, reject stale edits and keep
   automatic learning separate from declared facts.
4. **Performance.** Measure median and p95 retrieval, timeout rate, cached tokens and time to
   first token during normal chat, indexing and consolidation. The 30-minute quiet threshold
   applies to a conversation. It does not mean the inference server is idle.
5. **Inspection and correction.** Show pending, indexed and consolidated states, sources and
   history in a private owner view. Test correction, retraction, undo and backup behavior.
   Check that a retracted item cannot silently return through an older transcript.

Keep opt-in recall and recording independent. Repeat the privacy, retry and restart checks in
[the Pi guide](pi.md) after any change.
