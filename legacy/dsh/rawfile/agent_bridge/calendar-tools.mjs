/* CalendarKit runs through the native service without opening a calendar UI. */
import { defineTool } from '@deepseek-ai/dsh-tools';
import { dispatchAgentTool } from './bridge-client.mjs';

export function registerCalendarTools(ctx) {
  ctx.tools.register(defineTool({
    name: 'phone_calendar',
    description: 'Read and manage single events in calendars the system permits HdcCtl to access. Ordinary calendar permission does not imply every account or other app\'s entire calendar. list_calendars lists accessible calendars; query returns a time window; get reads an event and its version. create adds one event. update and delete require expected_version from get and reject recurring series. Changing a calendar needs user authorization. Time values are Unix milliseconds, never seconds. First use may require a foreground system permission dialog. Cancellation after a write starts cannot undo it: query the actual result before retrying.',
    timeoutMs: 95000,
    parameters: {
      action: { type: 'string', required: true, enum: ['list_calendars', 'query', 'get', 'create', 'update', 'delete'] },
      calendar_id: { type: 'integer', description: 'Observed positive calendar ID. Omit for the app-accessible default calendar.' },
      event_id: { type: 'integer', description: 'Observed positive event ID, required for get/update/delete.' },
      start_time: { type: 'integer', description: 'query only: required Unix milliseconds from 2000-01-01 through 2100-01-01.' },
      end_time: { type: 'integer', description: 'query only: required Unix milliseconds after start_time; maximum range 31 days.' },
      limit: { type: 'integer', description: 'query only: 1..100, default 50. Check truncated and narrow the time window when true.' },
      expected_version: { type: 'string', description: 'Required for update/delete: exact 64-character hexadecimal version from the latest get. On conflict reread; do not silently overwrite.' },
      event: { type: 'object', additionalProperties: false, description: 'create/update only. Create requires title, start_time and end_time. Update merges only provided fields with the actual current event. No recurring event writes.',
        properties: {
          title: { type: 'string', description: 'Nonblank title, maximum 1000 characters.' },
          start_time: { type: 'integer', description: 'Unix milliseconds from 2000 through 2100.' },
          end_time: { type: 'integer', description: 'Unix milliseconds strictly after start_time, event duration at most 366 days.' },
          description: { type: 'string', description: 'Maximum 5000 characters. Empty string clears it.' },
          location: { type: 'string', description: 'Maximum 1000 characters. Replaces location label and clears old coordinates.' },
          is_all_day: { type: 'boolean', description: 'System calendar normalizes all-day timestamps; get after writing to read its actual values.' },
          time_zone: { type: 'string', description: 'IANA time zone, maximum 100 characters, e.g. Asia/Shanghai; omit to retain/default.' },
          reminder_minutes: { type: 'array', items: { type: 'integer' }, description: 'Up to 5 integers, each -10080..10080 minutes. Positive is before the start; empty array clears reminders. System settings control notification delivery.' },
        } },
    },
    output: { schema: { type: 'object', additionalProperties: false,
      properties: { text: { type: 'string', required: true } } },
      render(_args, value) { return [{ type: 'text', text: value.text }]; } },
    async execute(args, exec) {
      const result = await dispatchAgentTool('hdcctl_calendar', args, 90000, { signal: exec?.signal });
      if (typeof result !== 'string' || result.length > 100000) throw new Error('Invalid calendar result.');
      return { text: result };
    },
  }));
}
