/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * Macaway display information channel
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

#ifndef FREERDP_CHANNEL_MWDISPLAY_CLIENT_MWDISPLAY_H
#define FREERDP_CHANNEL_MWDISPLAY_CLIENT_MWDISPLAY_H

#include <freerdp/channels/mwdisplay.h>

#ifdef __cplusplus
extern "C"
{
#endif

	typedef struct s_mwdisplay_client_context MwDisplayClientContext;

	/* Remembers the rate of a monitor (< MWDISPLAY_MAX_MONITORS) and sends it
	 * if the server has opened the channel; otherwise it goes out when the
	 * server does. 0 is not sent. */
	typedef UINT (*pcMwDisplaySetRefreshRate)(MwDisplayClientContext* context, UINT16 monitor,
	                                          UINT32 refresh_mhz);

	/* Remembers the HDR info of a monitor (< MWDISPLAY_MAX_MONITORS) and sends
	 * it like the refresh rate, when it changes. */
	typedef UINT (*pcMwDisplaySetHdrInfo)(MwDisplayClientContext* context, UINT16 monitor,
	                                      const MWDISPLAY_HDR_INFO* info);

	/* Sends MWDISPLAY_PDU_PRESENT_TIMING if the server has the channel open;
	 * otherwise it is dropped. */
	typedef UINT (*pcMwDisplaySendPresentTiming)(MwDisplayClientContext* context, UINT16 monitor,
	                                             UINT32 frames, INT32 slack_us);

	/* Sends MWDISPLAY_PDU_VBLANK_PERIOD if the server has the channel open;
	 * otherwise it is dropped. */
	typedef UINT (*pcMwDisplaySendVBlankPeriod)(MwDisplayClientContext* context, UINT16 monitor,
	                                            UINT32 period_ns);

	/* Set by the client: the server's MWDISPLAY_INHIBIT_* flags, on the channel's
	 * thread. 0 again when the channel closes. */
	typedef void (*pcMwDisplayInhibit)(MwDisplayClientContext* context, UINT32 flags);

	/* Remembers MWDISPLAY_VAIL_* flags and sends them like the refresh rate. */
	typedef UINT (*pcMwDisplaySetVail)(MwDisplayClientContext* context, UINT32 flags);

	/* Remembers MWDISPLAY_CURSOR_* flags and sends them like the VAIL flags. */
	typedef UINT (*pcMwDisplaySetCursorCaps)(MwDisplayClientContext* context, UINT32 flags);

	/* Set by the client: the MWDISPLAY_CURSOR_* flags the server took, 0 when
	 * the channel closes; and MWDISPLAY_PDU_CURSOR_POSITION. On the channel's
	 * thread. */
	typedef void (*pcMwDisplayCursorCaps)(MwDisplayClientContext* context, UINT32 flags);
	typedef void (*pcMwDisplayCursorPosition)(MwDisplayClientContext* context, UINT16 monitor,
	                                          INT32 x, INT32 y, UINT32 flags);

	/* Sends MWDISPLAY_PDU_VAIL_ACK if the server has the channel open. */
	typedef UINT (*pcMwDisplaySendVailAck)(MwDisplayClientContext* context, UINT16 monitor,
	                                       UINT64 presentId, UINT32 status);

	/* Sends MWDISPLAY_PDU_VAIL_BUFFER if the server has the channel open. */
	typedef UINT (*pcMwDisplaySendVailBuffer)(MwDisplayClientContext* context, UINT16 monitor,
	                                          UINT32 generation, UINT32 index, UINT64 token);

	/* Set by the client: MWDISPLAY_PDU_VAIL_TARGET and _PRESENT, on the
	 * channel's thread. */
	typedef void (*pcMwDisplayVailTarget)(MwDisplayClientContext* context, UINT16 monitor,
	                                      UINT32 generation, UINT32 width, UINT32 height,
	                                      UINT32 format, UINT32 luidLow, INT32 luidHigh);
	typedef void (*pcMwDisplayVailPresent)(MwDisplayClientContext* context, UINT16 monitor,
	                                       UINT64 presentId, UINT64 bufferId, INT32 x, INT32 y,
	                                       INT32 width, INT32 height, UINT32 colorspace,
	                                       UINT32 eotf);

	/* Set by the client: MWDISPLAY_PDU_HOST_PRESENT, on the channel's thread. */
	typedef void (*pcMwDisplayHostPresent)(MwDisplayClientContext* context, UINT16 monitor,
	                                       UINT64 presentId, UINT32 id, UINT32 textureWidth,
	                                       UINT32 textureHeight, INT32 x, INT32 y, INT32 width,
	                                       INT32 height, UINT32 colorspace, UINT32 eotf);

	struct s_mwdisplay_client_context
	{
		void* handle;
		void* custom;

		pcMwDisplaySetRefreshRate SetRefreshRate;
		pcMwDisplaySendPresentTiming SendPresentTiming;
		pcMwDisplayInhibit Inhibit;
		pcMwDisplaySetVail SetVail;
		pcMwDisplaySendVailAck SendVailAck;
		pcMwDisplaySendVailBuffer SendVailBuffer;
		pcMwDisplayVailTarget VailTarget;
		pcMwDisplayVailPresent VailPresent;
		pcMwDisplaySendVBlankPeriod SendVBlankPeriod;
		pcMwDisplaySetCursorCaps SetCursorCaps;
		pcMwDisplayCursorCaps CursorCaps;
		pcMwDisplayCursorPosition CursorPosition;
		pcMwDisplaySetHdrInfo SetHdrInfo;
		pcMwDisplayHostPresent HostPresent;
	};

#ifdef __cplusplus
}
#endif

#endif /* FREERDP_CHANNEL_MWDISPLAY_CLIENT_MWDISPLAY_H */
