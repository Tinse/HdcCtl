/* Standalone embedding probe; not an application script runtime. */
#include <stdio.h>
#include <string.h>
#include "quickjs.h"

static int ticks;
static int interrupt(JSRuntime *rt, void *opaque) {
  (void)rt; (void)opaque;
  return ++ticks > 100;
}

int main(void) {
  JSRuntime *rt = JS_NewRuntime();
  if (!rt) return 1;
  JS_SetMemoryLimit(rt, 16 * 1024 * 1024);
  JS_SetMaxStackSize(rt, 512 * 1024);
  JSContext *ctx = JS_NewContext(rt);
  if (!ctx) return 2;
  const char *code = "globalThis.answer=0; Promise.resolve(21).then(x=>answer=x*2)";
  JSValue result = JS_Eval(ctx, code, strlen(code), "probe.js", JS_EVAL_TYPE_GLOBAL);
  if (JS_IsException(result)) return 3;
  JS_FreeValue(ctx, result);
  JSContext *job_ctx = NULL;
  int job;
  while ((job = JS_ExecutePendingJob(rt, &job_ctx)) > 0) {}
  if (job < 0) return 4;
  JSValue global = JS_GetGlobalObject(ctx);
  JSValue answer = JS_GetPropertyStr(ctx, global, "answer");
  int32_t number = 0;
  int ok = JS_ToInt32(ctx, &number, answer) == 0 && number == 42;
  JS_FreeValue(ctx, answer);
  JS_FreeValue(ctx, global);
  if (!ok) return 5;
  JS_SetInterruptHandler(rt, interrupt, NULL);
  code = "while (true) {}";
  result = JS_Eval(ctx, code, strlen(code), "interrupt.js", JS_EVAL_TYPE_GLOBAL);
  if (!JS_IsException(result)) return 6;
  JSValue exception = JS_GetException(ctx);
  JS_FreeValue(ctx, exception);
  JS_FreeValue(ctx, result);
  JS_FreeContext(ctx);
  JS_FreeRuntime(rt);
  puts("promise jobs and interrupt: PASS");
  return 0;
}
