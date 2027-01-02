package org.example.accessiblepractice;

import static androidx.test.espresso.Espresso.onView;
import static androidx.test.espresso.action.ViewActions.*;
import static androidx.test.espresso.assertion.ViewAssertions.matches;
import static androidx.test.espresso.matcher.ViewMatchers.*;
import static org.junit.Assert.assertTrue;

import androidx.test.ext.junit.rules.ActivityScenarioRule;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import org.junit.Rule;
import org.junit.Test;
import org.junit.runner.RunWith;

@RunWith(AndroidJUnit4.class)
public final class PracticeTouchTest {
    @Rule public ActivityScenarioRule<PracticeActivity> activity =
        new ActivityScenarioRule<>(PracticeActivity.class);

    private void touch(int id) {
        if (id == R.id.stop || id == R.id.pause) {
            onView(withId(id)).perform(click());
        } else {
            onView(withId(id)).perform(scrollTo(), click());
        }
    }

    private void phrase(String value) {
        onView(withId(R.id.transcript)).perform(scrollTo(), replaceText(value), closeSoftKeyboard());
        touch(R.id.apply_transcript);
    }

    private void status(String expected) {
        onView(withId(R.id.status)).check(matches(withText(expected)));
    }

    @Test public void touchAndTranscriptAgree() {
        touch(R.id.open_practice);
        touch(R.id.next);
        status("READY | next | Item 2 | Standard");
        touch(R.id.open_practice);
        phrase("next item");
        status("READY | next | Item 2 | Standard");
        touch(R.id.magnify);
        status("READY | magnify | Item 2 | Large");
    }

    @Test public void pauseAndStopDenyFurtherActions() {
        touch(R.id.pause);
        phrase("next item");
        status("PAUSED | hold | Item 1 | Standard");
        touch(R.id.resume);
        phrase("next item");
        status("READY | next | Item 2 | Standard");
        touch(R.id.stop);
        phrase("next item");
        status("STOPPED | hold | Item 2 | Standard");
        touch(R.id.resume);
        status("STOPPED | hold | Item 2 | Standard");
    }

    @Test public void stoppedStateSurvivesRecreation() {
        touch(R.id.next);
        touch(R.id.stop);
        activity.getScenario().recreate();
        touch(R.id.resume);
        status("STOPPED | hold | Item 2 | Standard");
    }

    @Test public void largeLabeledButtonsAndUnknownPhrase() {
        activity.getScenario().onActivity(a -> {
            int[] ids = {R.id.stop, R.id.pause, R.id.resume, R.id.open_practice,
                R.id.describe, R.id.magnify, R.id.next, R.id.back, R.id.draft,
                R.id.apply_transcript};
            for (int id : ids) {
                android.widget.Button b = a.findViewById(id);
                float density = a.getResources().getDisplayMetrics().density;
                assertTrue(b.getMinimumHeight() / density >= 63f);
                // Actual multi-scale text fit and readability need device evidence.
                assertTrue(b.getTextSize() > 0f);
                assertTrue(b.getText().length() > 0);
            }
        });
        phrase("publish something");
        status("READY | clarify | Item 1 | Standard");
    }
}
