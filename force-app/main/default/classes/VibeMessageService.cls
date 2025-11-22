/**
 * VibeMessageService
 *
 * Description:
 * - Retrieves the latest user-visible message text for a MessagingSession or Case
 * - Performs simple sentiment scoring (positive, negative, neutral)
 * - Normalizes input text
 * - Returns a structured response for Agentforce Vibe components, LWCs, Flows, or Einstein insights
 *
 * Integration Notes:
 * - @AuraEnabled public static methods can be called directly from LWC, Flows, or Vibe components.
 * - The returned DTO (VibeMessageAnalysisResult) is serializable and suited for Einstein/GPT prompt inputs or Vibe renderers.
 * - For Flows, use analyzeMessageAura for a single Id or analyzeMessagesAura for bulk operations.
 *
 * Best Practices Included:
 * - Bulkified data access patterns (public API provides both single and bulk)
 * - Null handling and defensive checks
 * - Descriptive variable names, no hardcoded IDs
 * - with sharing for security; SOQL uses WITH SECURITY_ENFORCED where appropriate
 * - Early returns to reduce nesting
 */
public with sharing class VibeMessageService {
    /**
     * DTO for returning analysis that downstream components (e.g., Vibe/Einstein) can consume.
     */
    public class VibeMessageAnalysisResult {
        @AuraEnabled public Id inputId;
        @AuraEnabled public String inputType; // 'MessagingSession', 'Case', or 'Unknown'
        @AuraEnabled public String latestMessageText;
        @AuraEnabled public String normalizedText;
        @AuraEnabled public String sentiment; // 'Positive' | 'Negative' | 'Neutral'
        @AuraEnabled public Decimal score;    // -1.0..1.0
        @AuraEnabled public Boolean isSuccess;
        @AuraEnabled public String message;   // info or error message

        public VibeMessageAnalysisResult() {}
    }

    // Prefer enums over string constants
    public enum SENTIMENT_LABEL {
        POSITIVE, NEGATIVE, NEUTRAL
    }

    // Lightweight seed dictionaries
    private static final Set<String> POSITIVE_WORDS = new Set<String>{
        'good','great','excellent','awesome','love','like','happy','satisfied','amazing','fantastic','thanks','thank','helpful','wonderful','best','cool'
    };
    private static final Set<String> NEGATIVE_WORDS = new Set<String>{
        'bad','terrible','awful','hate','dislike','angry','unsatisfied','unhappy','poor','worst','bug','broken','issue','problem','delay','late'
    };

    /**
     * Public API - Single record analyze (Id may be MessagingSession.Id or Case.Id)
     * @param recordId MessagingSession Id or Case Id
     * @return VibeMessageAnalysisResult
     */
    @AuraEnabled(cacheable=true)
    public static VibeMessageAnalysisResult analyzeMessage(Id recordId) {
        if (recordId == null) {
            VibeMessageAnalysisResult res = new VibeMessageAnalysisResult();
            res.isSuccess = false;
            res.message = 'recordId is null';
            res.inputType = 'Unknown';
            return res;
        }
        List<Id> ids = new List<Id>{recordId};
        List<VibeMessageAnalysisResult> results = analyzeMessages(ids);
        return (results.isEmpty() ? new VibeMessageAnalysisResult() : results[0]);
    }

    /**
     * Bulk API - Analyze many records at once. Supports mix of MessagingSession and Case Ids.
     * @param recordIds List of Ids
     * @return List<VibeMessageAnalysisResult>
     */
    @AuraEnabled(cacheable=true)
    public static List<VibeMessageAnalysisResult> analyzeMessagesAura(List<Id> recordIds) {
        return analyzeMessages(recordIds);
    }

    // Core bulk implementation
    private static List<VibeMessageAnalysisResult> analyzeMessages(List<Id> recordIds) {
        List<VibeMessageAnalysisResult> results = new List<VibeMessageAnalysisResult>();
        if (recordIds == null || recordIds.isEmpty()) {
            return results;
        }

        // Partition Ids by SObject type via actual queries (prefix varies by orgs)
        Set<Id> caseIds = new Set<Id>();
        Set<Id> sessionIds = new Set<Id>();
        for (Id rId : recordIds) {
            if (rId == null) continue;
            // Optimistically try both; actual existence determined by queries below
            caseIds.add(rId);
            sessionIds.add(rId);
        }

        // Query Cases
        Map<Id, Case> caseById = new Map<Id, Case>();
        try {
            for (Case c : [
                SELECT Id, Subject, Description, LastModifiedDate
                FROM Case
                WHERE Id IN :caseIds
                WITH SECURITY_ENFORCED
            ]) {
                caseById.put(c.Id, c);
            }
        } catch (Exception e) {
            // Proceed safely, Unknown type will be handled
        }

        // Query MessagingSessions
        Map<Id, MessagingSession> sessionById = new Map<Id, MessagingSession>();
        try {
            for (MessagingSession ms : [
                SELECT Id, LastPublishedEndUserMessageId, MessagingChannelId, Status, LastModifiedDate
                FROM MessagingSession
                WHERE Id IN :sessionIds
                WITH SECURITY_ENFORCED
            ]) {
                sessionById.put(ms.Id, ms);
            }
        } catch (Exception e) {
            // Proceed safely
        }

        // Determine which sessions need message lookup
        Set<Id> sessionsNeedingMessages = new Set<Id>();
        for (Id rId : recordIds) {
            if (sessionById.containsKey(rId)) {
                sessionsNeedingMessages.add(rId);
            }
        }

        // Bulk query latest end-user message for each session
        Map<Id, MessagingEndUserMessage> latestMessageBySession = new Map<Id, MessagingEndUserMessage>();

        if (!sessionsNeedingMessages.isEmpty()) {
            // Prefer LastPublishedEndUserMessageId if present
            Set<Id> specificMessageIds = new Set<Id>();
            for (MessagingSession ms : sessionById.values()) {
                if (sessionsNeedingMessages.contains(ms.Id) && ms.LastPublishedEndUserMessageId != null) {
                    specificMessageIds.add(ms.LastPublishedEndUserMessageId);
                }
            }
            if (!specificMessageIds.isEmpty()) {
                try {
                    Map<Id, MessagingEndUserMessage> byId = new Map<Id, MessagingEndUserMessage>([
                        SELECT Id, MessagingSessionId, Text, CreatedDate
                        FROM MessagingEndUserMessage
                        WHERE Id IN :specificMessageIds
                        WITH SECURITY_ENFORCED
                    ]);
                    for (MessagingEndUserMessage mem : byId.values()) {
                        latestMessageBySession.put(mem.MessagingSessionId, mem);
                    }
                } catch (Exception e) {
                    // Fallback below
                }
            }

            // Fallback: query latest by CreatedDate for remaining sessions
            Set<Id> stillMissing = new Set<Id>();
            for (Id sid : sessionsNeedingMessages) {
                if (!latestMessageBySession.containsKey(sid)) {
                    stillMissing.add(sid);
                }
            }
            if (!stillMissing.isEmpty()) {
                try {
                    List<MessagingEndUserMessage> allMsgs = [
                        SELECT Id, MessagingSessionId, Text, CreatedDate
                        FROM MessagingEndUserMessage
                        WHERE MessagingSessionId IN :stillMissing
                        ORDER BY CreatedDate DESC
                        LIMIT 50000
                    ];
                    Set<Id> seen = new Set<Id>();
                    for (MessagingEndUserMessage m : allMsgs) {
                        if (!seen.contains(m.MessagingSessionId)) {
                            latestMessageBySession.put(m.MessagingSessionId, m);
                            seen.add(m.MessagingSessionId);
                        }
                        if (seen.size() == stillMissing.size()) break;
                    }
                } catch (Exception e) {
                    // Safe to proceed; results may be missing
                }
            }
        }

        // Optionally fetch channel metadata (not required for scoring, but useful context)
        Map<Id, MessagingChannel> channelById = new Map<Id, MessagingChannel>();
        if (!sessionById.isEmpty()) {
            Set<Id> channelIds = new Set<Id>();
            for (MessagingSession ms : sessionById.values()) {
                if (ms.MessagingChannelId != null) channelIds.add(ms.MessagingChannelId);
            }
            if (!channelIds.isEmpty()) {
                try {
                    for (MessagingChannel ch : [
                        SELECT Id, DeveloperName, MasterLabel
                        FROM MessagingChannel
                        WHERE Id IN :channelIds
                        WITH SECURITY_ENFORCED
                    ]) {
                        channelById.put(ch.Id, ch);
                    }
                } catch (Exception e) {
                    // Ignore failure; optional metadata
                }
            }
        }

        // Build results preserving input order
        for (Id rId : recordIds) {
            VibeMessageAnalysisResult res = new VibeMessageAnalysisResult();
            res.inputId = rId;
            res.isSuccess = true;
            res.message = 'Processed';

            Boolean handled = false;

            // MessagingSession path
            if (sessionById.containsKey(rId)) {
                handled = true;
                MessagingSession sess = sessionById.get(rId);
                res.inputType = 'MessagingSession';

                String textCandidate;
                if (latestMessageBySession.containsKey(sess.Id) && latestMessageBySession.get(sess.Id) != null) {
                    textCandidate = latestMessageBySession.get(sess.Id).Text;
                } else {
                    textCandidate = null;
                }

                if (textCandidate == null || textCandidate.trim().isEmpty()) {
                    res.isSuccess = false;
                    res.message = 'No end-user messages found for session';
                } else {
                    res.latestMessageText = textCandidate;
                    res.normalizedText = normalizeText(textCandidate);
                    Decimal scoreVal = getSentimentScore(textCandidate);
                    res.score = scoreVal;
                    res.sentiment = sentimentLabelFromScore(scoreVal);
                }
            }

            // Case path
            if (!handled && caseById.containsKey(rId)) {
                handled = true;
                Case c = caseById.get(rId);
                res.inputType = 'Case';
                String textCandidate = (c.Description == null ? null : c.Description.trim());
                if (String.isBlank(textCandidate)) {
                    res.isSuccess = false;
                    res.message = 'Case has no description';
                } else {
                    res.latestMessageText = textCandidate;
                    res.normalizedText = normalizeText(textCandidate);
                    Decimal scoreVal = getSentimentScore(textCandidate);
                    res.score = scoreVal;
                    res.sentiment = sentimentLabelFromScore(scoreVal);
                }
            }

            if (!handled) {
                res.inputType = 'Unknown';
                res.isSuccess = false;
                res.message = 'Unsupported Id type or record not found';
            }

            results.add(res);
        }

        return results;
    }

    /**
     * Public API - Sentiment scoring on arbitrary text.
     * Positive range: > 0
     * Negative range: < 0
     * Neutral: == 0
     */
    @AuraEnabled(cacheable=true)
    public static Decimal getSentimentScore(String text) {
        if (String.isBlank(text)) return 0;
        String norm = normalizeText(text);
        List<String> tokens = norm.split('\\s+');

        Integer positiveHits = 0;
        Integer negativeHits = 0;

        for (String t : tokens) {
            if (POSITIVE_WORDS.contains(t)) positiveHits++;
            if (NEGATIVE_WORDS.contains(t)) negativeHits++;
        }

        Integer total = positiveHits + negativeHits;
        if (total == 0) return 0;

        Decimal score = (Decimal.valueOf(positiveHits) - Decimal.valueOf(negativeHits)) / Decimal.valueOf(total);
        if (score > 1) score = 1;
        if (score < -1) score = -1;
        return score;
    }

    /**
     * Public API - Normalize text by lowercasing and stripping punctuation to help consistent tokenization.
     */
    @AuraEnabled(cacheable=true)
    public static String normalizeText(String input) {
        if (input == null) return '';
        String lowered = input.toLowerCase();
        String cleaned = lowered.replaceAll('[^a-z0-9]+', ' ').trim();
        cleaned = cleaned.replaceAll('\\s+', ' ').trim();
        return cleaned;
    }

    /**
     * Convenience single-record wrapper for Flows/LWCs that expect a single object return.
     */
    @AuraEnabled(cacheable=true)
    public static VibeMessageAnalysisResult analyzeMessageAura(Id recordId) {
        return analyzeMessage(recordId);
    }

    // Helper to convert score to label string value
    private static String sentimentLabelFromScore(Decimal score) {
        if (score == null) return String.valueOf(SENTIMENT_LABEL.NEUTRAL);
        if (score > 0) return String.valueOf(SENTIMENT_LABEL.POSITIVE);
        if (score < 0) return String.valueOf(SENTIMENT_LABEL.NEGATIVE);
        return String.valueOf(SENTIMENT_LABEL.NEUTRAL);
    }
}
