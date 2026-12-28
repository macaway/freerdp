/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * SDL Client tests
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

/* Frames sorted into the refreshes they were for. */
#include "../sdl_frame_columns.hpp"

#include <cstdio>

static bool failed = false;

/* Refreshes are at multiples of period. */
static void expect(SdlFrameColumns& columns, double period, double ready, double early, int gap,
                   int missed, bool pause, int line)
{
	const auto slack = (std::floor(ready / period) + 1.0) * period - ready;
	const auto p = columns.place(ready, slack, period);
	if ((std::abs(p.earlyMs - early) < 1e-6) && (p.gap == gap) && (p.missed == missed) &&
	    (p.pause == pause))
		return;
	(void)fprintf(stderr, "line %d: early %f, gap %d, missed %d, pause %d\n", line, p.earlyMs,
	              p.gap, p.missed, p.pause);
	failed = true;
}

int main()
{
	/* 100 Hz: a column reaches from 8 ms early to 2 ms late. */
	SdlFrameColumns c;
	expect(c, 10, 1007, 3, 0, 0, true, __LINE__);
	expect(c, 10, 1017, 3, 1, 0, false, __LINE__);
	expect(c, 10, 1022.5, 7.5, 1, 0, false, __LINE__);
	expect(c, 10, 1041, -1, 1, 0, false, __LINE__); /* late by 1 ms, still its column */
	expect(c, 10, 1047, 3, 1, 0, false, __LINE__);
	expect(c, 10, 1063, 7, 2, 1, false, __LINE__); /* 3 ms late: the next one, one missed */
	expect(c, 10, 1067, 3, 0, 0, false, __LINE__); /* a second frame in the same column */
	/* Every second refresh is a frame rate, not misses. */
	expect(c, 10, 1087, 3, 2, 0, false, __LINE__);
	expect(c, 10, 1107, 3, 2, 0, false, __LINE__);
	expect(c, 10, 1407, 3, 0, 0, true, __LINE__);

	/* 250 Hz: no room for late frames in a column. */
	SdlFrameColumns fast;
	expect(fast, 4, 1001, 3, 0, 0, true, __LINE__);
	expect(fast, 4, 1007.5, 0.5, 1, 0, false, __LINE__);
	expect(fast, 4, 1008.5, 3.5, 1, 0, false, __LINE__);
	return failed ? 1 : 0;
}
