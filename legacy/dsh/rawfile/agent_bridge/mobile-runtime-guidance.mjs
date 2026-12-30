export const MOBILE_RUNTIME_GUIDANCE =
      '手机嵌入式运行时没有独立 Node 可执行程序：PTC run_code 和 workflow 子进程执行不可用；' +
      '可使用 phone_javascript 在独立 Node worker 中运行代码，并通过 hdc() 调用手机工具。' +
      '普通会话、多 Agent/subagent、计划与定时任务继续使用原生 DSH 服务。' +
      '计划任务依赖引擎持续运行；应用退出或被系统挂起时不能保证准时触发，恢复策略以 DSH 实际调度器为准，不承诺系统唤醒或杀进程后执行。' +
      'glob/grep 使用手机应用工作区后端，不依赖桌面 ripgrep；返回不完整时缩小查询范围。' +
      '本机没有桌面 Bash、PowerShell、PTY 或 Office 转换程序，相关工具已关闭；' +
      '手机系统命令请显式使用 hdc_shell，它需要无线调试连接，权限身份和应用工作区不同，不能当作应用内部 shell。' +
      '普通工作区计算/读写可用 phone_javascript；minimal 预设也提供 read/write/edit 工作区文件工具。' +
      'plugin_manager 只提供本地清单查询；插件安装、移除、升级和启停修改不可用，请通过应用更新获取兼容运行时。';

export const inject = ['systemPrompt'];
export function apply(ctx) {
  ctx.systemPrompt.section({ name: 'hdcctl:mobile-execution', order: 405,
    text: () => MOBILE_RUNTIME_GUIDANCE });
}
