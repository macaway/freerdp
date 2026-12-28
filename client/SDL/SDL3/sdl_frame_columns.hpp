/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * Which refresh of the monitor a frame was for, for the stats overlay
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#pragma once

#include <algorithm>
#include <cmath>

/* Sorts frames into columns, one per refresh of the monitor. */
class SdlFrameColumns
{
  public:
	/* weaselwayd paces the guest so that frames are ready this long before the
	 * monitor's refresh (its PACING_TARGET_SLACK_US). */
	static constexpr double targetMs = 3.0;
	/* A longer time without a frame is a pause, not a stall. */
	static constexpr double pauseMs = 100.0;

	struct Place
	{
		double earlyMs = 0.0; /* ready this long before the column's refresh; below 0 after it */
		int gap = 0;          /* columns after the frame before, 0 for the same one */
		int missed = 0;       /* refreshes in between that should have had a frame */
		bool pause = false;   /* gap means nothing: the first frame, or one after a pause */
	};

	/* A column reaches half a refresh to both sides of this earlyMs. Above
	 * 166 Hz the target is less than half a refresh after the refresh before,
	 * so there a column is what lies between two refreshes. */
	[[nodiscard]] static double centerMs(double periodMs)
	{
		return std::min(targetMs, periodMs / 2.0);
	}

	/* The frame was ready at readyMs, slackMs before the next refresh. */
	[[nodiscard]] Place place(double readyMs, double slackMs, double periodMs)
	{
		const auto center = centerMs(periodMs);
		Place p;
		p.earlyMs = center + std::remainder(slackMs - center, periodMs);

		const auto refresh = readyMs + p.earlyMs;
		p.pause = (_run == 0) || (refresh - _refresh > pauseMs);
		if (!p.pause)
			p.gap = std::max(0, static_cast<int>(std::lround((refresh - _refresh) / periodMs)));

		/* Empty columns are normal at a lower frame rate. They are missed
		 * frames if every refresh had one until then. */
		if ((p.gap > 1) && (_run >= 4))
			p.missed = p.gap - 1;
		if (p.pause || (p.gap > 1))
			_run = 1;
		else
			_run += p.gap;
		_refresh = refresh;
		return p;
	}

  private:
	double _refresh = 0.0; /* of the last frame's column */
	int _run = 0;          /* columns in a row with a frame, up to the last */
};
