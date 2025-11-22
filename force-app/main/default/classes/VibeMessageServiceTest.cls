@IsTest
private class VibeMessageServiceTest {
    @TestSetup
    static void setupData() {
        // Create Cases for sentiment scenarios
        List<Case> cases = new List<Case>{
            new Case(Subject='Positive Case', Description='I love the amazing support, thanks!'),
            new Case(Subject='Negative Case', Description='This is the worst problem with a broken feature'),
            new Case(Subject='Neutral Case', Description='General inquiry about product features')
        };
        insert cases;

        // Create a Messaging Channel
        MessagingChannel ch = new MessagingChannel(DeveloperName='TestChannel', MasterLabel='Test Channel');
        insert ch;

        // Create Messaging Sessions
        List<MessagingSession> sessions = new List<MessagingSession>{
            new MessagingSession(MessagingChannelId=ch.Id, Status='Open'),
            new MessagingSession(MessagingChannelId=ch.Id, Status='Open'),
            new MessagingSession(MessagingChannelId=ch.Id, Status='Open')
        };
        insert sessions;

        // Insert End User Messages history
        // Session 0: Positive
        MessagingEndUserMessage m1a = new MessagingEndUserMessage(MessagingSessionId=sessions[0].Id, Text='hello');
        MessagingEndUserMessage m1b = new MessagingEndUserMessage(MessagingSessionId=sessions[0].Id, Text='I love this product, fantastic support!');
        // Session 1: Negative
        MessagingEndUserMessage m2a = new MessagingEndUserMessage(MessagingSessionId=sessions[1].Id, Text='there is a problem and it is broken');
        MessagingEndUserMessage m2b = new MessagingEndUserMessage(MessagingSessionId=sessions[1].Id, Text='this is the worst experience');
        // Session 2: Neutral
        MessagingEndUserMessage m3a = new MessagingEndUserMessage(MessagingSessionId=sessions[2].Id, Text='I have a question about the price');
        insert new List<MessagingEndUserMessage>{ m1a, m1b, m2a, m2b, m3a };

        // Prefer the LastPublishedEndUserMessageId path for session[0]
        sessions[0].LastPublishedEndUserMessageId = m1b.Id;
        update sessions;
    }

    @IsTest
    static void testAnalyzeSingleCasePositive() {
        Case c = [SELECT Id, Description FROM Case WHERE Subject = 'Positive Case' LIMIT 1];
        Test.startTest();
        VibeMessageService.VibeMessageAnalysisResult res = VibeMessageService.analyzeMessage(c.Id);
        Test.stopTest();

        System.assertEquals(c.Id, res.inputId, 'Should echo input Id');
        System.assertEquals('Case', res.inputType, 'Should detect Case');
        System.assertNotEquals(null, res.latestMessageText, 'Should have text');
        System.assertEquals('Positive', res.sentiment, 'Expected Positive sentiment');
        System.assert(res.score > 0, 'Positive score should be > 0');
        System.assertEquals(true, res.isSuccess, 'Should be successful');
    }

    @IsTest
    static void testAnalyzeSingleCaseNegative() {
        Case c = [SELECT Id, Description FROM Case WHERE Subject = 'Negative Case' LIMIT 1];
        Test.startTest();
        VibeMessageService.VibeMessageAnalysisResult res = VibeMessageService.analyzeMessage(c.Id);
        Test.stopTest();

        System.assertEquals('Case', res.inputType);
        System.assertEquals('Negative', res.sentiment, 'Expected Negative sentiment');
        System.assert(res.score < 0, 'Negative score should be < 0');
        System.assertEquals(true, res.isSuccess);
    }

    @IsTest
    static void testAnalyzeSingleCaseNeutral() {
        Case c = [SELECT Id, Description FROM Case WHERE Subject = 'Neutral Case' LIMIT 1];
        Test.startTest();
        VibeMessageService.VibeMessageAnalysisResult res = VibeMessageService.analyzeMessage(c.Id);
        Test.stopTest();

        System.assertEquals('Case', res.inputType);
        System.assertEquals('Neutral', res.sentiment, 'Expected Neutral sentiment');
        System.assertEquals(true, res.isSuccess);
    }

    @IsTest
    static void testAnalyzeMessagingSessionsBulk() {
        List<MessagingSession> sessions = [
            SELECT Id, LastPublishedEndUserMessageId, MessagingChannelId, Status
            FROM MessagingSession
            WHERE Status = 'Open'
            ORDER BY CreatedDate ASC
        ];
        System.assertEquals(3, sessions.size(), 'Expected 3 sessions from setup');

        List<Id> allIds = new List<Id>{ sessions[0].Id, sessions[1].Id, sessions[2].Id };
        Test.startTest();
        List<VibeMessageService.VibeMessageAnalysisResult> results =
            VibeMessageService.analyzeMessagesAura(allIds);
        Test.stopTest();

        System.assertEquals(3, results.size(), 'Should return three results');
        Map<Id, VibeMessageService.VibeMessageAnalysisResult> byId = new Map<Id, VibeMessageService.VibeMessageAnalysisResult>();
        for (VibeMessageService.VibeMessageAnalysisResult r : results) {
            byId.put(r.inputId, r);
            System.assertEquals('MessagingSession', r.inputType, 'Should detect MessagingSession');
            System.assertEquals(true, r.isSuccess, 'Expected success per session when messages exist');
            System.assertNotEquals(null, r.latestMessageText, 'Latest message should be populated');
        }

        System.assertEquals('Positive', byId.get(sessions[0].Id).sentiment);
        System.assertEquals('Negative', byId.get(sessions[1].Id).sentiment);
        System.assertEquals('Neutral', byId.get(sessions[2].Id).sentiment);
    }

    @IsTest
    static void testHelpersNormalizeAndScore() {
        String raw = 'Amazing!!! Support was GREAT, but one issue...';
        Test.startTest();
        String normalized = VibeMessageService.normalizeText(raw);
        Decimal score = VibeMessageService.getSentimentScore(raw);
        Test.stopTest();

        System.assert(!String.isBlank(normalized), 'Normalized text should not be blank');
        System.assert(normalized.contains('amazing'), 'Should contain normalized positive token');
        System.assert(score > 0, 'Expected overall positive score');
    }

    @IsTest
    static void testUnknownIdHandling() {
        Account a = new Account(Name='Temp');
        insert a;

        Test.startTest();
        VibeMessageService.VibeMessageAnalysisResult res = VibeMessageService.analyzeMessage(a.Id);
        Test.stopTest();

        System.assertEquals(false, res.isSuccess, 'Unknown type should be unsuccessful');
        System.assertEquals('Unknown', res.inputType, 'Should be marked Unknown');
        System.assertEquals('Unsupported Id type or record not found', res.message);
    }

    @IsTest
    static void testAnalyzeMessageAuraDelegates() {
        // Additional coverage for the Aura wrapper
        Case c = [SELECT Id FROM Case WHERE Subject = 'Positive Case' LIMIT 1];
        Test.startTest();
        VibeMessageService.VibeMessageAnalysisResult r1 = VibeMessageService.analyzeMessageAura(c.Id);
        List<VibeMessageService.VibeMessageAnalysisResult> r2 = VibeMessageService.analyzeMessagesAura(new List<Id>{c.Id});
        Test.stopTest();
        System.assertNotEquals(null, r1, 'Wrapper should return a result');
        System.assertEquals(1, r2.size(), 'Bulk wrapper should return one result');
    }
}
