package org.example.accessiblepractice;

import android.app.Activity;
import android.graphics.Color;
import android.os.Bundle;
import android.text.InputType;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

/** Demonstration controls only, deliberately disconnected from real device/account actions. */
public final class PracticeActivity extends Activity {
    private PracticeState state;
    private TextView status;

    @Override public void onCreate(Bundle saved) {
        super.onCreate(saved);
        state = saved == null ? new PracticeState() : PracticeState.restore(
            saved.getString("mode"), saved.getString("outcome"),
            saved.getInt("item"), saved.getBoolean("large"));

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.BLACK);
        root.setPadding(dp(16), dp(28), dp(16), dp(12));

        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setBackgroundColor(Color.BLACK);
        LinearLayout panel = new LinearLayout(this);
        panel.setOrientation(LinearLayout.VERTICAL);
        panel.setPadding(0, 0, 0, dp(16));
        scroll.addView(panel, new ScrollView.LayoutParams(
            ScrollView.LayoutParams.MATCH_PARENT, ScrollView.LayoutParams.WRAP_CONTENT));

        TextView title = new TextView(this);
        title.setText("Practice controls (simulated)");
        title.setTextColor(Color.WHITE);
        title.setTextSize(26);
        root.addView(title);

        status = new TextView(this);
        status.setId(R.id.status);
        status.setTextColor(Color.WHITE);
        status.setTextSize(22);
        status.setPadding(0, dp(12), 0, dp(12));
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        root.addView(status);
        // Keep pause and stop on a fixed, non-scrolling row.
        LinearLayout safety = new LinearLayout(this);
        safety.setOrientation(LinearLayout.HORIZONTAL);
        addSafetyControl(safety, R.id.stop, "Stop", PracticeState.Action.STOP);
        addSafetyControl(safety, R.id.pause, "Pause", PracticeState.Action.PAUSE);
        root.addView(safety);
        root.addView(scroll, new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f));
        addControl(panel, R.id.resume, "Resume", PracticeState.Action.RESUME);
        addControl(panel, R.id.open_practice, "Open practice", PracticeState.Action.OPEN);
        addControl(panel, R.id.describe, "What is on screen", PracticeState.Action.DESCRIBE);
        addControl(panel, R.id.magnify, "Make text bigger", PracticeState.Action.MAGNIFY);
        addControl(panel, R.id.next, "Next item", PracticeState.Action.NEXT);
        addControl(panel, R.id.back, "Go back", PracticeState.Action.BACK);
        addControl(panel, R.id.draft, "Draft sample feedback", PracticeState.Action.DRAFT);

        EditText transcript = new EditText(this);
        transcript.setId(R.id.transcript);
        transcript.setHint("Practice transcript (fabricated)");
        transcript.setContentDescription("Practice transcript");
        transcript.setSaveEnabled(false);
        transcript.setTextColor(Color.WHITE);
        transcript.setHintTextColor(Color.LTGRAY);
        transcript.setTextSize(20);
        transcript.setInputType(InputType.TYPE_CLASS_TEXT);
        transcript.setMinHeight(dp(64));
        panel.addView(transcript, dimensions());

        Button apply = new Button(this);
        apply.setId(R.id.apply_transcript);
        apply.setText("Apply practice phrase");
        configure(apply);
        apply.setOnClickListener(v -> {
            state.transcript(transcript.getText().toString());
            transcript.setText("");
            render();
        });
        panel.addView(apply, dimensions());
        setContentView(root);
        render();
    }

    @Override protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putString("mode", state.mode());
        out.putString("outcome", state.outcome());
        out.putInt("item", state.item());
        out.putBoolean("large", state.magnified());
    }

    private void render() {
        status.setTextSize(state.magnified() ? 32 : 22);
        status.setText(state.summary());
    }

    private void addSafetyControl(LinearLayout row, int id, String label, PracticeState.Action action) {
        Button b = control(id, label, action);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
            0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f);
        params.setMargins(dp(2), dp(6), dp(2), dp(6));
        row.addView(b, params);
    }

    private void addControl(LinearLayout panel, int id, String label, PracticeState.Action action) {
        panel.addView(control(id, label, action), dimensions());
    }

    private Button control(int id, String label, PracticeState.Action action) {
        Button b = new Button(this);
        b.setId(id);
        b.setText(label);
        configure(b);
        b.setOnClickListener(v -> {
            state.touch(action);
            render();
        });
        return b;
    }

    private void configure(Button button) {
        button.setAllCaps(false);
        button.setTextColor(Color.BLACK);
        button.setBackgroundTintList(android.content.res.ColorStateList.valueOf(Color.WHITE));
        button.setTextSize(22);
        button.setMinHeight(dp(64));
        button.setPadding(dp(12), dp(8), dp(12), dp(8));
    }

    private LinearLayout.LayoutParams dimensions() {
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        params.setMargins(0, dp(6), 0, dp(6));
        return params;
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}
