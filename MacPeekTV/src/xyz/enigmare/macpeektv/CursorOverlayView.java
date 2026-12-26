package xyz.enigmare.macpeektv;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.view.View;

/**
 * High-contrast bright red arrow cursor with thick black outline and thin white inner rim
 * so it remains clearly visible on both dark TV apps (YouTube/Netflix) and bright web pages.
 */
public final class CursorOverlayView extends View {
    public static final int TIP_OFFSET_PX = 4;

    private final Path arrowPath = new Path();
    private final Paint fillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint outerStrokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint innerStrokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final int viewWidthPx;
    private final int viewHeightPx;

    public CursorOverlayView(Context context) {
        super(context);
        float density = context.getResources().getDisplayMetrics().density;
        float scale = Math.max(1.0f, density) * 1.35f;

        // Crisp classic arrow geometry whose tip sits at (TIP_OFFSET_PX, TIP_OFFSET_PX).
        float ox = TIP_OFFSET_PX;
        float oy = TIP_OFFSET_PX;
        arrowPath.moveTo(ox, oy);
        arrowPath.lineTo(ox, oy + 24f * scale);
        arrowPath.lineTo(ox + 6.2f * scale, oy + 18.2f * scale);
        arrowPath.lineTo(ox + 10.6f * scale, oy + 27.0f * scale);
        arrowPath.lineTo(ox + 14.3f * scale, oy + 25.1f * scale);
        arrowPath.lineTo(ox + 10.0f * scale, oy + 16.5f * scale);
        arrowPath.lineTo(ox + 17.5f * scale, oy + 16.5f * scale);
        arrowPath.close();

        fillPaint.setStyle(Paint.Style.FILL);
        fillPaint.setColor(Color.parseColor("#FF2424"));

        outerStrokePaint.setStyle(Paint.Style.STROKE);
        outerStrokePaint.setColor(Color.BLACK);
        outerStrokePaint.setStrokeWidth(Math.max(4.0f, 3.4f * scale));
        outerStrokePaint.setStrokeJoin(Paint.Join.ROUND);
        outerStrokePaint.setStrokeCap(Paint.Cap.ROUND);

        innerStrokePaint.setStyle(Paint.Style.STROKE);
        innerStrokePaint.setColor(Color.WHITE);
        innerStrokePaint.setStrokeWidth(Math.max(1.4f, 1.1f * scale));
        innerStrokePaint.setStrokeJoin(Paint.Join.ROUND);
        innerStrokePaint.setStrokeCap(Paint.Cap.ROUND);

        viewWidthPx = Math.round(ox + 24f * scale);
        viewHeightPx = Math.round(oy + 34f * scale);
    }

    public int getCursorWidthPx() {
        return viewWidthPx;
    }

    public int getCursorHeightPx() {
        return viewHeightPx;
    }

    @Override
    protected void onMeasure(int widthMeasureSpec, int heightMeasureSpec) {
        setMeasuredDimension(viewWidthPx, viewHeightPx);
    }

    @Override
    protected void onDraw(Canvas canvas) {
        super.onDraw(canvas);
        // Black outer contrast border, then white inner rim, then bright red fill.
        canvas.drawPath(arrowPath, outerStrokePaint);
        canvas.drawPath(arrowPath, fillPaint);
        canvas.drawPath(arrowPath, innerStrokePaint);
    }
}
