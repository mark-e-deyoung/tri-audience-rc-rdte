package org.example.accessiblepractice;

import java.util.Locale;

/** Inert in-memory fixture only; no external effects or permissions. */
public final class PracticeState {
    public enum Action {
        OPEN("open practice"), DESCRIBE("what is on screen"),
        MAGNIFY("make text bigger"), NEXT("next item"), BACK("go back"),
        DRAFT("draft sample feedback"), PAUSE("pause"), RESUME("resume"), STOP("stop");
        final String phrase;
        Action(String phrase) { this.phrase = phrase; }
    }

    private enum Mode { READY, PAUSED, STOPPED }
    private Mode mode = Mode.READY;
    private String outcome = "waiting";
    private int item = 1;
    private boolean magnified = false;

    /** This accepts a fabricated transcript, not live audio. Unknown entries have no effect. */
    public void transcript(String value) {
        if (mode == Mode.STOPPED) {
            outcome = "hold";
            return;
        }
        String normalized = value == null ? "" : value.trim().toLowerCase(Locale.ROOT);
        for (Action action : Action.values()) {
            if (action.phrase.equals(normalized)) {
                touch(action);
                return;
            }
        }
        outcome = "clarify";
    }

    /** A single shared semantic transition for touches and fabricated transcripts. */
    public void touch(Action action) {
        if (mode == Mode.STOPPED) {
            outcome = "hold";
            return;
        }
        if (action == null) {
            outcome = "clarify";
            return;
        }
        if (action == Action.STOP) {
            mode = Mode.STOPPED;
            outcome = "stop";
            return;
        }
        if (action == Action.PAUSE) {
            mode = Mode.PAUSED;
            outcome = "pause";
            return;
        }
        if (action == Action.RESUME) {
            mode = Mode.READY;
            outcome = "resume";
            return;
        }
        if (mode == Mode.PAUSED) {
            outcome = "hold";
            return;
        }
        switch (action) {
            case OPEN: item = 1; outcome = "open"; break;
            case DESCRIBE: outcome = "describe"; break;
            case MAGNIFY: magnified = true; outcome = "magnify"; break;
            case NEXT: item = Math.min(3, item + 1); outcome = "next"; break;
            case BACK: item = Math.max(1, item - 1); outcome = "back"; break;
            case DRAFT: outcome = "draft"; break;
            default: outcome = "clarify";
        }
    }

    public boolean magnified() { return magnified; }
    public String mode() { return mode.name(); }
    public String outcome() { return outcome; }
    public int item() { return item; }

    /** Restore only this fixture's finite state after Android UI recreation. */
    public static PracticeState restore(String modeName, String outcomeName, int itemValue, boolean large) {
        PracticeState s = new PracticeState();
        try {
            s.mode = Mode.valueOf(modeName);
            if (!java.util.Arrays.asList("waiting", "hold", "clarify", "open", "describe",
                    "magnify", "next", "back", "draft", "pause", "resume", "stop")
                    .contains(outcomeName) || itemValue < 1 || itemValue > 3) {
                throw new IllegalArgumentException("Invalid fixture state");
            }
            s.outcome = outcomeName;
            s.item = itemValue;
            s.magnified = large;
        } catch (RuntimeException invalid) {
            s.mode = Mode.STOPPED;
            s.outcome = "hold";
        }
        return s;
    }

    public String summary() {
        return mode.name() + " | " + outcome + " | Item " + item
                + " | " + (magnified ? "Large" : "Standard");
    }
}
