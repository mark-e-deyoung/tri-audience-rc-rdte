package org.example.accessiblepractice;

public final class PracticeStateTest {
    private static int cases;
    private static void equal(String expected, String actual) {
        if (!expected.equals(actual)) {
            throw new AssertionError("Expected: " + expected + " but was: " + actual);
        }
        cases++;
    }

    public static void main(String[] args) {
        for (PracticeState.Action action : PracticeState.Action.values()) {
            PracticeState a = new PracticeState();
            PracticeState b = new PracticeState();
            a.touch(action);
            b.transcript(action.phrase);
            equal(a.summary(), b.summary());
        }
        PracticeState s = new PracticeState();
        s.touch(PracticeState.Action.NEXT);
        equal("READY | next | Item 2 | Standard", s.summary());
        s.touch(PracticeState.Action.PAUSE);
        s.transcript("next item");
        equal("PAUSED | hold | Item 2 | Standard", s.summary());
        s.transcript("resume");
        s.transcript("make text bigger");
        equal("READY | magnify | Item 2 | Large", s.summary());
        s.transcript("something unknown");
        equal("READY | clarify | Item 2 | Large", s.summary());
        s.touch(PracticeState.Action.STOP);
        s.transcript("resume");
        equal("STOPPED | hold | Item 2 | Large", s.summary());
        PracticeState restored = PracticeState.restore(s.mode(), s.outcome(), s.item(), s.magnified());
        restored.transcript("next item");
        equal("STOPPED | hold | Item 2 | Large", restored.summary());
        restored.transcript("unrecognized speech");
        equal("STOPPED | hold | Item 2 | Large", restored.summary());
        equal("STOPPED | hold | Item 1 | Standard",
                PracticeState.restore("UNKNOWN", "invalid", 0, false).summary());
        System.out.println("PASS: " + cases + " semantic-state assertions; no Android runtime or speech recognition");
    }
}
