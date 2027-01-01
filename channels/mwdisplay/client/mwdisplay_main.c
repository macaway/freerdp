/**
 * FreeRDP: A Remote Desktop Protocol Implementation
 * Macaway display information channel, see freerdp/channels/mwdisplay.h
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

#include <freerdp/config.h>

#include <winpr/assert.h>
#include <winpr/synch.h>
#include <winpr/stream.h>

#include <freerdp/client/channels.h>
#include <freerdp/channels/log.h>
#include <freerdp/client/mwdisplay.h>

#define TAG CHANNELS_TAG("mwdisplay.client")

typedef struct
{
	GENERIC_DYNVC_PLUGIN base;
	MwDisplayClientContext* context;

	/* The client sets the rate on its own thread, the channel opens and
	 * closes on the channel thread. */
	CRITICAL_SECTION lock;
	IWTSVirtualChannel* channel; /* while the server has it open */
	UINT32 refresh_mhz[MWDISPLAY_MAX_MONITORS]; /* 0 until the client knows it */
	UINT32 vail_flags;
	UINT32 cursor_flags;
	BOOL hdr_known[MWDISPLAY_MAX_MONITORS];
	MWDISPLAY_HDR_INFO hdr[MWDISPLAY_MAX_MONITORS];
} MWDISPLAY_PLUGIN;

/* Under the lock. */
static UINT mwdisplay_send_hdr_info(MWDISPLAY_PLUGIN* ww, UINT16 monitor)
{
	BYTE pdu[40];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));
	const MWDISPLAY_HDR_INFO* info = &ww->hdr[monitor];

	if (!ww->channel || !ww->hdr_known[monitor])
		return CHANNEL_RC_OK;

	Stream_Write_UINT16(s, MWDISPLAY_PDU_HDR_INFO);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT32(s, info->flags);
	Stream_Write_UINT32(s, info->sdrWhite);
	Stream_Write_UINT32(s, info->maxLuminance);
	Stream_Write_UINT32(s, info->maxFullFrame);
	Stream_Write_UINT32(s, info->minLuminance);
	for (size_t i = 0; i < ARRAYSIZE(info->primaries); i++)
		Stream_Write_UINT16(s, info->primaries[i]);

	WLog_Print(ww->base.log, WLOG_INFO,
	           "monitor %" PRIu16 ": HDR 0x%" PRIx32 ", SDR white %" PRIu32 " nits, peak %" PRIu32
	           " nits",
	           monitor, info->flags, info->sdrWhite, info->maxLuminance);
	return ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
}

/* Under the lock. */
static UINT mwdisplay_send_cursor_caps(MWDISPLAY_PLUGIN* ww)
{
	BYTE pdu[8];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));

	if (!ww->channel || ww->cursor_flags == 0)
		return CHANNEL_RC_OK;

	Stream_Write_UINT16(s, MWDISPLAY_PDU_CURSOR_CAPS);
	Stream_Write_UINT16(s, 0);
	Stream_Write_UINT32(s, ww->cursor_flags);
	return ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
}

/* Under the lock. */
static UINT mwdisplay_send_vail_caps(MWDISPLAY_PLUGIN* ww)
{
	BYTE pdu[8];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));

	if (!ww->channel || ww->vail_flags == 0)
		return CHANNEL_RC_OK;

	Stream_Write_UINT16(s, MWDISPLAY_PDU_VAIL_CAPS);
	Stream_Write_UINT16(s, 0);
	Stream_Write_UINT32(s, ww->vail_flags);
	return ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
}

/* Under the lock. */
static UINT mwdisplay_send_refresh_rate(MWDISPLAY_PLUGIN* ww, UINT16 monitor)
{
	BYTE pdu[8];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));

	if (!ww->channel || ww->refresh_mhz[monitor] == 0)
		return CHANNEL_RC_OK;

	Stream_Write_UINT16(s, MWDISPLAY_PDU_REFRESH_RATE);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT32(s, ww->refresh_mhz[monitor]);

	WLog_Print(ww->base.log, WLOG_DEBUG, "monitor %" PRIu16 ": refresh rate %" PRIu32 " mHz",
	           monitor, ww->refresh_mhz[monitor]);
	return ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
}

static void mwdisplay_inhibit(MWDISPLAY_PLUGIN* ww, UINT32 flags)
{
	WLog_Print(ww->base.log, WLOG_DEBUG, "inhibit 0x%08" PRIx32, flags);
	if (ww->context->Inhibit)
		ww->context->Inhibit(ww->context, flags);
}

static UINT mwdisplay_on_data_received(IWTSVirtualChannelCallback* pChannelCallback, wStream* data)
{
	GENERIC_CHANNEL_CALLBACK* callback = (GENERIC_CHANNEL_CALLBACK*)pChannelCallback;
	WINPR_ASSERT(callback);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)callback->plugin;
	WINPR_ASSERT(ww);

	if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 4))
		return ERROR_INVALID_DATA;
	const UINT16 type = Stream_Get_UINT16(data);
	const UINT16 monitor = Stream_Get_UINT16(data);

	if (type == MWDISPLAY_PDU_VAIL_TARGET)
	{
		if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 24))
			return ERROR_INVALID_DATA;
		const UINT32 generation = Stream_Get_UINT32(data);
		const UINT32 width = Stream_Get_UINT32(data);
		const UINT32 height = Stream_Get_UINT32(data);
		const UINT32 format = Stream_Get_UINT32(data);
		const UINT32 luidLow = Stream_Get_UINT32(data);
		const INT32 luidHigh = Stream_Get_INT32(data);
		WLog_Print(ww->base.log, WLOG_DEBUG,
		           "monitor %" PRIu16 ": VAIL target %" PRIu32 ", %" PRIu32 "x%" PRIu32
		           " on %08" PRIx32 ":%08" PRIx32,
		           monitor, generation, width, height, (UINT32)luidHigh, luidLow);
		if (ww->context->VailTarget)
			ww->context->VailTarget(ww->context, monitor, generation, width, height, format,
			                        luidLow, luidHigh);
		return CHANNEL_RC_OK;
	}
	if (type == MWDISPLAY_PDU_VAIL_PRESENT)
	{
		if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 32))
			return ERROR_INVALID_DATA;
		const UINT64 presentId = Stream_Get_UINT64(data);
		const UINT64 bufferId = Stream_Get_UINT64(data);
		const INT32 x = Stream_Get_INT32(data);
		const INT32 y = Stream_Get_INT32(data);
		const INT32 width = Stream_Get_INT32(data);
		const INT32 height = Stream_Get_INT32(data);
		UINT32 colorspace = 0;
		UINT32 eotf = 0;
		if (Stream_GetRemainingLength(data) >= 8)
		{
			colorspace = Stream_Get_UINT32(data);
			eotf = Stream_Get_UINT32(data);
		}
		if (ww->context->VailPresent)
			ww->context->VailPresent(ww->context, monitor, presentId, bufferId, x, y, width, height,
			                         colorspace, eotf);
		return CHANNEL_RC_OK;
	}

	if (type == MWDISPLAY_PDU_HOST_PRESENT)
	{
		if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 44))
			return ERROR_INVALID_DATA;
		const UINT64 presentId = Stream_Get_UINT64(data);
		const UINT32 id = Stream_Get_UINT32(data);
		const UINT32 textureWidth = Stream_Get_UINT32(data);
		const UINT32 textureHeight = Stream_Get_UINT32(data);
		const INT32 x = Stream_Get_INT32(data);
		const INT32 y = Stream_Get_INT32(data);
		const INT32 width = Stream_Get_INT32(data);
		const INT32 height = Stream_Get_INT32(data);
		const UINT32 colorspace = Stream_Get_UINT32(data);
		const UINT32 eotf = Stream_Get_UINT32(data);
		if (ww->context->HostPresent)
			ww->context->HostPresent(ww->context, monitor, presentId, id, textureWidth,
			                         textureHeight, x, y, width, height, colorspace, eotf);
		return CHANNEL_RC_OK;
	}

	if (type == MWDISPLAY_PDU_CURSOR_POSITION)
	{
		if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 12))
			return ERROR_INVALID_DATA;
		const INT32 x = Stream_Get_INT32(data);
		const INT32 y = Stream_Get_INT32(data);
		const UINT32 flags = Stream_Get_UINT32(data);
		if (ww->context->CursorPosition)
			ww->context->CursorPosition(ww->context, monitor, x, y, flags);
		return CHANNEL_RC_OK;
	}
	if (type == MWDISPLAY_PDU_CURSOR_CAPS)
	{
		if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 4))
			return ERROR_INVALID_DATA;
		const UINT32 flags = Stream_Get_UINT32(data);
		WLog_Print(ww->base.log, WLOG_DEBUG, "cursor caps 0x%08" PRIx32 " taken", flags);
		if (ww->context->CursorCaps)
			ww->context->CursorCaps(ww->context, flags);
		return CHANNEL_RC_OK;
	}

	/* Other types are for a newer client. */
	if (type != MWDISPLAY_PDU_INHIBIT)
		return CHANNEL_RC_OK;
	if (!Stream_CheckAndLogRequiredLengthWLog(ww->base.log, data, 4))
		return ERROR_INVALID_DATA;
	mwdisplay_inhibit(ww, Stream_Get_UINT32(data));
	return CHANNEL_RC_OK;
}

static UINT mwdisplay_on_open(IWTSVirtualChannelCallback* pChannelCallback)
{
	GENERIC_CHANNEL_CALLBACK* callback = (GENERIC_CHANNEL_CALLBACK*)pChannelCallback;
	WINPR_ASSERT(callback);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)callback->plugin;
	WINPR_ASSERT(ww);

	EnterCriticalSection(&ww->lock);
	ww->channel = callback->channel;
	UINT rc = CHANNEL_RC_OK;
	for (UINT16 i = 0; (i < MWDISPLAY_MAX_MONITORS) && (rc == CHANNEL_RC_OK); i++)
		rc = mwdisplay_send_refresh_rate(ww, i);
	for (UINT16 i = 0; (i < MWDISPLAY_MAX_MONITORS) && (rc == CHANNEL_RC_OK); i++)
		rc = mwdisplay_send_hdr_info(ww, i);
	if (rc == CHANNEL_RC_OK)
		rc = mwdisplay_send_vail_caps(ww);
	if (rc == CHANNEL_RC_OK)
		rc = mwdisplay_send_cursor_caps(ww);
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_on_close(IWTSVirtualChannelCallback* pChannelCallback)
{
	GENERIC_CHANNEL_CALLBACK* callback = (GENERIC_CHANNEL_CALLBACK*)pChannelCallback;
	WINPR_ASSERT(callback);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)callback->plugin;
	WINPR_ASSERT(ww);

	EnterCriticalSection(&ww->lock);
	if (ww->channel == callback->channel)
		ww->channel = nullptr;
	LeaveCriticalSection(&ww->lock);
	mwdisplay_inhibit(ww, 0);
	/* Nobody tells the client where the cursor is any more. */
	if (ww->context->CursorCaps)
		ww->context->CursorCaps(ww->context, 0);

	if (ww->base.listener_callback && ww->base.listener_callback->channel_callback == callback)
		ww->base.listener_callback->channel_callback = nullptr;
	free(callback);
	return CHANNEL_RC_OK;
}

static UINT mwdisplay_set_refresh_rate(MwDisplayClientContext* context, UINT16 monitor,
                                       UINT32 refresh_mhz)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	if (monitor >= MWDISPLAY_MAX_MONITORS)
		return ERROR_INVALID_PARAMETER;

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (refresh_mhz != ww->refresh_mhz[monitor])
	{
		ww->refresh_mhz[monitor] = refresh_mhz;
		rc = mwdisplay_send_refresh_rate(ww, monitor);
	}
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_set_hdr_info(MwDisplayClientContext* context, UINT16 monitor,
                                   const MWDISPLAY_HDR_INFO* info)
{
	WINPR_ASSERT(context);
	WINPR_ASSERT(info);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	if (monitor >= MWDISPLAY_MAX_MONITORS)
		return ERROR_INVALID_PARAMETER;

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (!ww->hdr_known[monitor] || (memcmp(info, &ww->hdr[monitor], sizeof(*info)) != 0))
	{
		ww->hdr[monitor] = *info;
		ww->hdr_known[monitor] = TRUE;
		rc = mwdisplay_send_hdr_info(ww, monitor);
	}
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_send_present_timing(MwDisplayClientContext* context, UINT16 monitor,
                                          UINT32 frames, INT32 slack_us)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	BYTE pdu[12];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));
	Stream_Write_UINT16(s, MWDISPLAY_PDU_PRESENT_TIMING);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT32(s, frames);
	Stream_Write_INT32(s, slack_us);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (ww->channel)
		rc = ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_send_vblank_period(MwDisplayClientContext* context, UINT16 monitor,
                                         UINT32 period_ns)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	BYTE pdu[8];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));
	Stream_Write_UINT16(s, MWDISPLAY_PDU_VBLANK_PERIOD);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT32(s, period_ns);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (ww->channel)
		rc = ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_set_vail(MwDisplayClientContext* context, UINT32 flags)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (flags != ww->vail_flags)
	{
		ww->vail_flags = flags;
		rc = mwdisplay_send_vail_caps(ww);
	}
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_set_cursor_caps(MwDisplayClientContext* context, UINT32 flags)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (flags != ww->cursor_flags)
	{
		ww->cursor_flags = flags;
		rc = mwdisplay_send_cursor_caps(ww);
	}
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_send_vail_ack(MwDisplayClientContext* context, UINT16 monitor,
                                    UINT64 presentId, UINT32 status)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	BYTE pdu[16];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));
	Stream_Write_UINT16(s, MWDISPLAY_PDU_VAIL_ACK);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT64(s, presentId);
	Stream_Write_UINT32(s, status);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (ww->channel)
		rc = ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_send_vail_buffer(MwDisplayClientContext* context, UINT16 monitor,
                                       UINT32 generation, UINT32 index, UINT64 token)
{
	WINPR_ASSERT(context);
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)context->handle;
	WINPR_ASSERT(ww);

	BYTE pdu[20];
	wStream sbuffer = WINPR_C_ARRAY_INIT;
	wStream* s = Stream_StaticInit(&sbuffer, pdu, sizeof(pdu));
	Stream_Write_UINT16(s, MWDISPLAY_PDU_VAIL_BUFFER);
	Stream_Write_UINT16(s, monitor);
	Stream_Write_UINT32(s, generation);
	Stream_Write_UINT32(s, index);
	Stream_Write_UINT64(s, token);

	UINT rc = CHANNEL_RC_OK;
	EnterCriticalSection(&ww->lock);
	if (ww->channel)
		rc = ww->channel->Write(ww->channel, sizeof(pdu), pdu, nullptr);
	LeaveCriticalSection(&ww->lock);
	return rc;
}

static UINT mwdisplay_plugin_initialize(GENERIC_DYNVC_PLUGIN* base,
                                        WINPR_ATTR_UNUSED rdpContext* rcontext,
                                        WINPR_ATTR_UNUSED rdpSettings* settings)
{
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)base;
	WINPR_ASSERT(ww);

	MwDisplayClientContext* context =
	    (MwDisplayClientContext*)calloc(1, sizeof(MwDisplayClientContext));
	if (!context)
		return CHANNEL_RC_NO_MEMORY;

	if (!InitializeCriticalSectionAndSpinCount(&ww->lock, 0))
	{
		free(context);
		return ERROR_INTERNAL_ERROR;
	}

	context->handle = ww;
	context->SetRefreshRate = mwdisplay_set_refresh_rate;
	context->SetHdrInfo = mwdisplay_set_hdr_info;
	context->SendPresentTiming = mwdisplay_send_present_timing;
	context->SendVBlankPeriod = mwdisplay_send_vblank_period;
	context->SetVail = mwdisplay_set_vail;
	context->SetCursorCaps = mwdisplay_set_cursor_caps;
	context->SendVailAck = mwdisplay_send_vail_ack;
	context->SendVailBuffer = mwdisplay_send_vail_buffer;
	ww->base.iface.pInterface = ww->context = context;
	return CHANNEL_RC_OK;
}

static void mwdisplay_plugin_terminated(GENERIC_DYNVC_PLUGIN* base)
{
	MWDISPLAY_PLUGIN* ww = (MWDISPLAY_PLUGIN*)base;
	WINPR_ASSERT(ww);

	if (!ww->context)
		return;
	DeleteCriticalSection(&ww->lock);
	free(ww->context);
}

static const IWTSVirtualChannelCallback mwdisplay_callbacks = { mwdisplay_on_data_received,
	                                                            mwdisplay_on_open,
	                                                            mwdisplay_on_close, nullptr };

FREERDP_ENTRY_POINT(UINT VCAPITYPE mwdisplay_DVCPluginEntry(IDRDYNVC_ENTRY_POINTS* pEntryPoints))
{
	return freerdp_generic_DVCPluginEntry(pEntryPoints, TAG, MWDISPLAY_DVC_CHANNEL_NAME,
	                                      sizeof(MWDISPLAY_PLUGIN),
	                                      sizeof(GENERIC_CHANNEL_CALLBACK), &mwdisplay_callbacks,
	                                      mwdisplay_plugin_initialize, mwdisplay_plugin_terminated);
}
