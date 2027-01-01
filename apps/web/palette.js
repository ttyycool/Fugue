// The Web Shell's command palette (⇧⌘P) with its pages, and the phone's settings panel. The page
// (apps/web/index.html) loads this file on first use, or once it is idle on a desktop-size
// screen; `sh scripts/build-web-shell.sh` serves it as fugue-palette.js.gz, without its whole-line
// comments. Desktop references: CommandPaletteView.swift (rows, root list, pages), PaletteSearch.swift
// (ranking), PaletteKeywords.swift (keywords), PaletteChoices.swift (value pages), Workspace.swift
// (PaletteSubpage, cancelPalette).
//
// The first part (FuguePaletteCore: search, catalogue, keywords, Chinese strings) touches no DOM:
// WebPaletteParityTests runs it in JavaScriptCore against the app's own PaletteSearch.
(function(G){
'use strict';

// ── Search: PaletteSearch.swift, word by word ──
// Each query word matches on its own: 0 the title starts with it, +1 a title word starts with it,
// +2 it is inside the title, +3 a keyword word starts with it, +4 it is inside a keyword word, +5
// its letters appear in order in the title; a word that matches none excludes the command. Sort by
// the sum, then shorter titles, then catalogue order.
var WORD_SPLIT=/[^\p{L}\p{N}]+/u;
function tokens(q){return String(q||'').toLowerCase().split(/\s+/).filter(function(w){return w.length>0;});}
function chars(s){return Array.from(s);}
function inOrder(word,text){
  var at=0,cs=chars(word),ts=chars(text);
  for(var i=0;i<cs.length;i++){
    var j=ts.indexOf(cs[i],at);if(j<0)return false;at=j+1;
  }
  return true;
}
function score(title,keywords,query){
  var words=tokens(query);if(!words.length)return 0;
  var lowered=String(title).toLowerCase();
  var titleWords=lowered.split(WORD_SPLIT).filter(function(w){return w.length>0;});
  var kw=[];(keywords||[]).forEach(function(k){String(k).toLowerCase().split(/\s+/).forEach(function(w){if(w)kw.push(w);});});
  var total=0;
  for(var i=0;i<words.length;i++){
    var w=words[i];
    if(lowered.indexOf(w)===0)continue;
    if(titleWords.some(function(t){return t.indexOf(w)===0;}))total+=1;
    else if(lowered.indexOf(w)>=0)total+=2;
    else if(kw.some(function(k){return k.indexOf(w)===0;}))total+=3;
    else if(kw.some(function(k){return k.indexOf(w)>=0;}))total+=4;
    else if(inOrder(w,lowered))total+=5;
    else return null;
  }
  return total;
}
function ranked(items,titleOf,keywordsOf,query){
  var big=Number.MAX_SAFE_INTEGER;
  return items.map(function(item,i){
    var t=titleOf(item),s=score(t,keywordsOf?keywordsOf(item):[],query);
    return {item:item,s:s==null?big:s,n:chars(t).length,i:i};
  }).sort(function(a,b){return a.s-b.s||a.n-b.n||a.i-b.i;}).map(function(x){return x.item;});
}
// The parts of the title to highlight: each query word of two or more letters at its best place
// (the title start, then a word start, then anywhere), merged and in order. [start, end) indices.
function highlights(title,query){
  var lower=String(title).toLowerCase(),out=[];
  tokens(query).forEach(function(w){
    if(chars(w).length<2)return;
    var at=-1;
    if(lower.indexOf(w)===0)at=0;
    else{
      var from=0;
      while(from<=lower.length){
        var j=lower.indexOf(w,from);if(j<0)break;
        if(j===0||WORD_SPLIT.test(lower.charAt(j-1))){at=j;break;}
        from=j+1;
      }
      if(at<0)at=lower.indexOf(w);
    }
    if(at>=0)out.push([at,at+w.length]);
  });
  out.sort(function(a,b){return a[0]-b[0];});
  var merged=[];
  out.forEach(function(r){var last=merged[merged.length-1];if(last&&r[0]<=last[1])last[1]=Math.max(last[1],r[1]);else merged.push(r.slice());});
  return merged;
}

// ── Keywords (PaletteKeywords.swift) for the commands the web has, keyed by pin ──
var KW={
  closeOtherTabs:'close other tabs windows kill only keep',
  floatPane:'pane float floating window dock undock detach overlay pop out tile',
  minimizeFloating:'pane floating window hide show toggle minimize minimise restore taskbar capsule stash scratchpad',
  minimizeAllFloating:'pane floating windows all hide show toggle minimize minimise restore taskbar capsule stash scratchpad',
  movePaneToNewTab:'pane block move new window tab detach split',
  movePaneToTab:'pane block move tab window send other existing join',
  jumpToPreviousPrompt:'jump scroll previous prompt command mark shell integration up back history',
  jumpToNextPrompt:'jump scroll next prompt command mark shell integration down forward',
  insertPath:'insert path file folder directory cursor type paste complete browse',
  newFloatingPane:'pane new create open float floating window terminal overlay popup scratchpad',
  toggleActivitySounds:'play sounds program activity chime alert audio mute',
  changeShortcut:'keyboard key binding bindings keybinding keybindings rebind record hotkey shortcut',
  changeSession:'session switch jump go',
  renameWorkspace:'rename session name title',
  newSession:'create session add',
  nextSession:'cycle session forward',
  previousSession:'cycle session back',
  closeSession:'close kill destroy delete session',
  refreshSessions:'reload sync sessions',
  collapseOtherSessions:'collapse fold hide other all sessions sidebar focus',
  renameTab:'rename tab window name title',
  newTab:'create tab window add',
  closeTab:'close tab window',
  nextTab:'cycle tab window forward',
  previousTab:'cycle tab window back',
  moveTabLeft:'move tab window reorder left up earlier',
  moveTabRight:'move tab window reorder right down later',
  moveTabTo:'move tab session another window send transfer group',
  goToDirectory:'go to directory folder path cd new tab open navigate',
  toggleFullScreen:'full screen fullscreen enter exit window',
  splitLeft:'pane split terminal divide new left',
  splitColumns:'pane split terminal divide new right',
  splitUp:'pane split terminal divide new above up',
  splitRows:'pane split terminal divide new below down',
  splitBestFit:'pane split terminal divide new automatic best fit',
  zoomPane:'pane zoom maximize restore terminal',
  'focusPaneDirection.0':'pane focus navigate left',
  'focusPaneDirection.1':'pane focus navigate right',
  'focusPaneDirection.2':'pane focus navigate up above',
  'focusPaneDirection.3':'pane focus navigate down below',
  previousPane:'pane focus previous back',
  nextPane:'pane focus next forward',
  'movePaneDirection.0':'pane move swap rearrange left',
  'movePaneDirection.1':'pane move swap rearrange right',
  'movePaneDirection.2':'pane move swap rearrange up above',
  'movePaneDirection.3':'pane move swap rearrange down below',
  balanceSplits:'pane split balance equalize equalise evenly distribute resize layout',
  closePane:'pane close remove terminal',
  closeOtherPanes:'close other panes kill only keep focused',
  find:'find search text scrollback highlight',
  scrollFocusedPageUp:'scroll page up back scrollback history',
  scrollFocusedPageDown:'scroll page down forward scrollback history',
  copyPaneID:'pane block id identifier copy clipboard target agent capture',
  copyFromPane:'copy selection clipboard text terminal',
  pasteIntoPane:'paste clipboard insert text terminal',
  selectAllInPane:'select all selection text terminal scrollback',
  renamePane:'rename pane block name title label',
  'subpage.theme':'theme colour color scheme palette appearance',
  'choice.terminalFont':'terminal font family typeface typography monospace appearance',
  'choice.fontSize':'terminal font size point pt text typography larger smaller zoom',
  'subpage.cursorStyle':'terminal cursor shape block bar underline default',
  'choice.blinkInterval':'terminal cursor blink rate speed interval milliseconds',
  'paneStyle.comfortable':'pane style density spacing layout',
  'paneStyle.compact':'pane style density spacing layout',
  toggleSplitHeaders:'pane header title icon controls chrome split supersplit show hide',
  'tabStyle.above':'tab style orientation placement view',
  'tabStyle.left':'tab style orientation placement view',
  'tabStyle.right':'tab style orientation placement view',
  'choice.animationStyle':'animation style motion snappy natural spring off panes sidebar',
  'choice.language':'language interface english chinese locale translation',
  'choice.lightTheme':'light mode theme colour color scheme palette appearance',
  'choice.darkTheme':'dark mode theme colour color scheme palette appearance',
  'choice.characterSpacing':'character spacing letter spacing cell width adjust-cell-width tracking',
  'choice.lineHeight':'line height cell height leading line spacing adjust-cell-height percent',
  'choice.horizontalPadding':'padding x horizontal left right side inset margin gutter terminal pane',
  'choice.verticalPadding':'padding y vertical top bottom inset margin terminal pane status line',
  'colorScheme.auto':'appearance light dark system color scheme',
  'colorScheme.light':'appearance light dark system color scheme',
  'colorScheme.dark':'appearance light dark system color scheme',
  toggleActivityInTabs:'program activity status tab indicators progress working dots badge',
  toggleSystemNotifications:'program activity system notifications background agent notify',
  'status.working':'program activity status enable disable tabs notifications badge sound',
  'status.blocked':'program activity status enable disable tabs notifications badge sound',
  'status.error':'program activity status enable disable tabs notifications badge sound',
  'status.done':'program activity status enable disable tabs notifications badge sound',
  toggleSidebar:'sidebar collapse expand fold hide show tabs',
  activity:'activity mode view filter working waiting attention programs status sidebar tabs',
  showActivityBySession:'activity mode view filter group grouping by session sessions sidebar tabs',
  showActivityByPriority:'activity mode view filter group grouping by priority blocked failed done working idle sidebar tabs',
  filterSidebar:'filter search find type query focus keyboard sidebar activity tabs sessions hosts',
  copyWebShellTabLink:'',
  'subpage.interfaceStyle':'interface style surface material glass classic system modern',
  toggleTintWithTheme:'interface tint theme colors colours palette themed blended',
  'choice.selectionForeground':'terminal selection color highlight text fill foreground background fg bg theme cell',
  'choice.selectionBackground':'terminal selection color highlight text fill foreground background fg bg theme cell',
  'choice.copyOnSelection':'terminal selection automatic copy clipboard mouse',
  toggleLigatures:'ligatures font-feature calt liga arrows operators terminal',
  'choice.boldItalic':'font-synthetic-style font-style-bold font-style-italic synthetic pseudo fake faux bold italic oblique slant pixel font regular upright terminal',
  'subpage.optionKey':'terminal option alt meta escape compose keyboard left right',
  toggleForceCursor:'terminal cursor shape force override ignore application requests',
  autobalanceSplits:'auto balance equalize even split pane resize new create close automatic',
  toggleFocusFollowsMouse:'hover pointer sloppy mouse focus pane active select',
  toggleActiveBorder:'highlight focus ring outline border accent active focused pane indicator',
  toggleTextContrast:'improve text contrast terminal colors readability legibility accessibility',
  'choice.tabIconCount':'show tab icons pane icons number count how many',
  'choice.tabIconColor':'use color for tab icons colour monochrome tint',
  'choice.sidebarTextSize':'sidebar text size tab title larger bigger system',
  'choice.inactiveFade':'fade inactive panes dim unfocused panes',
  toggleFadeInactiveWindows:'fade panes content inactive windows background window dim',
  toggleSmoothScrolling:'smooth scrolling trackpad terminal history pixel scroll',
  toggleGeneratedTitles:'prefer generated titles tab names program title shell title',
  toggleIdleProcesses:'include idle processes activity filter popup agents ready',
  toggleProcessesInTabs:'show each process in tabs activity filter popup panes rows',
  toggleTerminalNotifications:'terminal notifications osc 9 osc 777 programs native',
  gridMode:'terminal size grid fit browser follow desktop columns rows resize web'
};
// Keywords a command adds besides its pin's (CommandPaletteView.swift's `keywords:`).
var EXTRA_KW={agentRelay:['handoff','relay','t3code','claude','codex','traex','trae','agy','antigravity','cursor','agent','fusion'],renameWorkspace:['Rename Workspace'],newLocalSession:['new','session','local','this mac','本机','本地'],
  newSessionOnHost:['new','session','create','add','host','remote','server','machine','choose','新建','会话','远程','主机'],
  addRemoteHost:['host','remote','add','server','machine','url','http','https','ssh','connect'],
  editRemoteHost:['edit','rename','host','remote','server','machine','label','name','编辑','改名','重命名','远程主机'],
  manageRemoteHosts:['Remote Hosts','SSH','Settings']};
function keywordsFor(pin){var k=(EXTRA_KW[pin]||[]).slice();if(KW[pin])k.push(KW[pin]);return k;}

// ── Chinese (Localization/zh-Hans.lproj/Localizable.strings), for the strings the palette uses ──
// Generated from the app's table; WebPaletteParityTests checks every entry against it.
var ZH={/*ZH-BEGIN*/
"%d in history":"历史 %d 条",
", ":"、",
"0–48 pt":"0–48 pt",
"14 pt":"14 pt",
"8 pt–64 pt":"8 pt–64 pt",
"Above":"顶部",
"Accent":"强调色",
"Access Token":"访问令牌",
"Action":"操作",
"Active Pane":"活动窗格",
"Activity":"活动",
"Add Remote Host":"添加远程主机",
"Add Remote Host…":"添加远程主机…",
"Add handoff note or filter agents…":"输入接力指令或筛选目标智能体…",
"Added":"已添加",
"Adjust unreadable text against its background.":"调整与背景对比度过低而难以阅读的文本。",
"Advanced":"高级",
"Agent":"Agent",
"Always":"始终",
"Always draws bold or slanted text, even when the font doesn't include those styles.":"始终绘制粗体或倾斜文本，即使字体不包含这些样式。",
"Animation Style":"动画样式",
"Answer in Terminal":"在终端作答",
"Antigravity":"Antigravity",
"App":"App",
"Appearance":"外观",
"Auto":"自动",
"Auto Color Scheme":"自动配色方案",
"Autobalance splits":"自动均衡拆分",
"Automatic (by keyboard layout)":"自动（按键盘布局）",
"Back":"返回",
"Background":"背景",
"Background task":"后台任务",
"Balance Splits":"平衡拆分",
"Bar":"竖线",
"Bind & Stream to Feishu":"绑定并流式同步至飞书",
"Bind to Feishu Group":"绑定到飞书群聊",
"Blink interval":"闪烁间隔",
"Blink speed":"闪烁速度",
"Block":"块状",
"Bold and Italic":"粗体和斜体",
"Bold and italic":"粗体和斜体",
"Bold and italic text draw like regular text.":"粗体和斜体文本与常规文本的绘制方式相同。",
"Bold only":"仅粗体",
"Bold text draws at the regular weight. Italic uses the font's italic, faked if it has none.":"粗体文本以常规字重绘制。斜体使用字体自带的斜体，若无则模拟生成。",
"Built-in":"内建",
"Cancel":"取消",
"Cancel Shortcut Recording":"取消录制快捷键",
"Cancelled":"已取消",
"Cell Background":"单元格背景色",
"Cell Foreground":"单元格前景色",
"Change Animation Style":"更改动画样式",
"Change Blocked Status":"更改“等待中”状态",
"Change Bold and Italic Style":"更改粗体和斜体样式",
"Change Character Spacing":"更改字符间距",
"Change Cursor Blink Interval":"更改光标闪烁间隔",
"Change Cursor Style":"更改光标样式",
"Change Dark Theme":"更改深色主题",
"Change Done Status":"更改“已完成”状态",
"Change Error Status":"更改“出错”状态",
"Change Horizontal Padding":"更改水平内边距",
"Change Inactive Pane Fade":"更改非活动窗格淡化程度",
"Change Interface Style":"更改界面样式",
"Change Keybinding":"更改按键绑定",
"Change Language":"更改语言",
"Change Light Theme":"更改浅色主题",
"Change Line Height":"更改行高",
"Change Option Key Behavior":"更改 Option 键行为",
"Change Session…":"切换会话…",
"Change Shortcut":"更改快捷键",
"Change Shortcut…":"更改快捷键…",
"Change Sidebar Text Size":"更改侧栏文字大小",
"Change Tab Icon Color":"更改标签页图标颜色",
"Change Tab Icon Count":"更改标签页图标数量",
"Change Terminal Font":"更改终端字体",
"Change Terminal Font Size":"更改终端字号",
"Change Theme":"更改主题",
"Change Theme…":"更改主题…",
"Change Vertical Padding":"更改垂直内边距",
"Change Working Status":"更改“运行中”状态",
"Changes are saved locally on this Mac.":"更改将保存在此 Mac 本地。",
"Character Spacing":"字符间距",
"Character spacing":"字符间距",
"Choose a host":"选择主机",
"Choose a preset or enter a whole number from 0 to 2000 ms":"选择预设，或输入 0 到 2000 ms 之间的整数",
"Classic":"经典",
"Clear Terminal":"清除终端",
"Close":"关闭",
"Close Other Panes":"关闭其他窗格",
"Close Other Tabs":"关闭其他标签页",
"Close Pane":"关闭窗格",
"Close Session":"关闭会话",
"Close Tab":"关闭标签页",
"Close Window":"关闭窗口",
"Code → Review":"编码 → 审查",
"Collapse History Matches":"收起历史匹配",
"Collapse Other Sessions":"折叠其他会话",
"Collapse Session":"折叠会话",
"Color":"颜色",
"Color scheme":"配色方案",
"Colors":"颜色",
"Comfortable":"宽松",
"Comfortable Pane Style":"宽松窗格样式",
"Command Palette":"命令面板",
"Command Palette…":"命令面板…",
"Command search":"命令搜索",
"Commands":"命令",
"Compact":"紧凑",
"Compact Pane Style":"紧凑窗格样式",
"Compare Claude Code & Codex Side-by-Side":"Claude Code 与 Codex 分屏并行对比",
"Completed":"已完成",
"Composes characters":"组合字符",
"Connect":"连接",
"Connected":"已连接",
"Connecting…":"正在连接…",
"Connection lost":"连接已断开",
"Connection refused":"连接被拒绝",
"Connection timed out":"连接超时",
"Content":"内容",
"Continue Task":"继续推进任务",
"Copied":"已拷贝",
"Copy":"拷贝",
"Copy Config File Path":"拷贝配置文件路径",
"Copy Debug Info":"拷贝调试信息",
"Copy Handoff Packet (.fugue/relay/latest.md)":"复制接力上下文包 (.fugue/relay/latest.md)",
"Copy Link":"拷贝链接",
"Copy Pane ID":"拷贝窗格 ID",
"Copy Version Info":"拷贝版本信息",
"Copy Web Shell Link":"复制 Web Shell 链接",
"Copy Web Shell Link to Current Tab":"复制当前标签页的 Web Shell 链接",
"Copy Web Shell URL":"复制 Web Shell 永久链接",
"Copy from Pane":"从窗格拷贝",
"Copy matched text":"复制匹配内容",
"Copy on selection":"选中即拷贝",
"Could not open the preview":"无法打开预览",
"Could not reach fugue-server on %@":"无法连接 %@ 上的 fugue-server",
"Create a session on This Mac":"在此 Mac 上新建会话",
"Current":"当前",
"Current Session":"当前会话",
"Cursor":"光标",
"Cursor Blink Interval":"光标闪烁间隔",
"Cursor Style":"光标样式",
"Cursor style":"光标样式",
"Custom":"自定",
"Custom color":"自定颜色",
"Customize pane behavior":"自定窗格行为",
"Dark":"深色",
"Dark Color Scheme":"深色配色方案",
"Debug → Fix":"排障 → 修复",
"Decrease Font Size":"减小字号",
"Default":"默认",
"Diagnose & Fix":"定位并修复报错",
"Did you mean to close the other tabs?":"要关闭其他标签页吗？",
"Direct":"直连",
"Disable Activity Sounds":"停用活动提示音",
"Disable Autobalance Splits":"停用自动平衡拆分",
"Disable Fade Panes for Inactive Windows":"停用淡化非活动窗口的窗格",
"Disable Focus Follows Mouse":"停用焦点跟随鼠标",
"Disable Force Cursor Style":"停用强制光标样式",
"Disable Prefer Generated Titles":"停用优先使用生成的标题",
"Disable Smooth Scrolling":"停用平滑滚动",
"Disable Terminal Font Ligatures":"停用终端字体连字",
"Disable Terminal Notifications":"停用终端通知",
"Disable Text Contrast Correction":"停用文本对比度校正",
"Disconnect Host":"断开主机",
"Disconnected":"未连接",
"Dismiss Notice":"关闭通知",
"Display name in sidebar":"侧栏中显示的名称",
"Dock Pane":"停靠窗格",
"Done":"已完成",
"Edit":"编辑",
"Edit Host…":"编辑主机…",
"Edit Remote Host":"编辑远程主机",
"Edit Remote Host…":"编辑远程主机…",
"Enable Activity Sounds":"启用活动提示音",
"Enable Autobalance Splits":"启用自动平衡拆分",
"Enable Fade Panes for Inactive Windows":"启用淡化非活动窗口的窗格",
"Enable Focus Follows Mouse":"启用焦点跟随鼠标",
"Enable Force Cursor Style":"启用强制光标样式",
"Enable Prefer Generated Titles":"启用优先使用生成的标题",
"Enable Smooth Scrolling":"启用平滑滚动",
"Enable Terminal Font Ligatures":"启用终端字体连字",
"Enable Terminal Notifications":"启用终端通知",
"Enable Text Contrast Correction":"启用文本对比度校正",
"Enable status":"启用状态",
"English":"English",
"Enter Full Screen":"进入全屏",
"Enter a host name.":"请输入主机名称。",
"Enter a line height from -25% to 100%":"输入 -25% 到 100% 之间的行高",
"Enter a padding from 0 pt to 48 pt":"输入 0 pt 到 48 pt 之间的内边距",
"Enter a server’s address, an ssh:// login, or a socket path.":"请输入服务器地址、ssh:// 登录信息或 socket 路径。",
"Enter a size from 8 pt to 64 pt":"输入 8 pt 到 64 pt 之间的字号",
"Enter a spacing from -5 px to 20 px, or -50% to 100%":"输入 -5 px 到 20 px 或 -50% 到 100% 之间的间距",
"Enter a valid SSH address, such as ssh://user@host.":"请输入有效的 SSH 地址，例如 ssh://user@host。",
"Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.":"请输入 HTTP 或 HTTPS URL、ssh:// 地址、主机名与端口，或绝对 socket 路径。",
"Enter an absolute Unix socket path, such as /tmp/fugue/server.sock.":"请输入绝对 Unix socket 路径，例如 /tmp/fugue/server.sock。",
"Exclude Idle Processes from Activity":"在活动中排除空闲进程",
"Exit Full Screen":"退出全屏",
"Expand History Matches":"展开历史匹配",
"Expand Session":"展开会话",
"Export":"导出",
"Extra High":"更高",
"Fade":"淡化",
"Fade Inactive Panes":"淡化非活动窗格",
"Failed":"出错",
"Failed to launch fugue-server: %@":"启动 fugue-server 失败：%@",
"Fast":"快",
"Filter":"筛选",
"Find":"查找",
"Find Next":"查找下一个",
"Find Previous":"查找上一个",
"Find…":"查找…",
"Float Pane":"浮动窗格",
"Floating Window":"浮动窗口",
"Focus Next Pane":"聚焦下一个窗格",
"Focus Pane Down":"聚焦下方窗格",
"Focus Pane Left":"聚焦左侧窗格",
"Focus Pane Right":"聚焦右侧窗格",
"Focus Pane Up":"聚焦上方窗格",
"Focus Previous Pane":"聚焦上一个窗格",
"Focus Relay Partner (%@)":"定位接力搭档 (%@)",
"Focus Tab Filter":"聚焦标签页筛选",
"For active panes":"对活动窗格",
"For active tabs":"对活动标签页",
"Force style":"强制样式",
"Foreground":"前景",
"Fugue Diagnostics":"Fugue 诊断",
"Fugue Server is not running":"Fugue Server 未运行",
"Fugue connects to the address and saves it on this Mac.":"Fugue 会连接到该地址并将其保存在此 Mac 上。",
"Fugue runs every terminal in Fugue Server, and it could not be started or reached.":"Fugue 的所有终端都运行在 Fugue Server 中，但它无法启动或连接。",
"Glass":"玻璃",
"Go to":"前往",
"Go to Anything":"前往任意位置",
"Go to Directory":"前往目录",
"Go to Directory…":"前往目录…",
"Grant System Permissions…":"授予系统权限…",
"Handoff Role":"接力角色预设",
"Hide Activity":"隐藏活动",
"Hide Activity in Tabs":"在标签页中隐藏活动",
"Hide Border on Active Pane":"在活动窗格上隐藏边框",
"Hide Each Process in Tabs":"在标签页中隐藏每个进程",
"Hide Pane Headers":"隐藏窗格标题栏",
"Hide Sidebar":"隐藏侧栏",
"Hide System Notifications":"隐藏系统通知",
"High":"高",
"Highlight active pane edges":"高亮活动窗格边缘",
"History %d of %d":"历史 %d/%d",
"History Matches (%d)":"历史记录匹配 (%d)",
"Horizontal Padding":"水平内边距",
"Host Address":"主机地址",
"Host Name":"主机名称",
"Host address cannot contain spaces.":"主机地址不能包含空格。",
"Host name not found":"找不到这个主机名",
"If the font has them":"字体包含时",
"Ignore application requests to change cursor shape.":"忽略应用程序更改光标形状的请求。",
"Implement Plan":"按方案编写实现",
"Improve text contrast":"提高文本对比度",
"Include Idle Processes in Activity":"在活动中包含空闲进程",
"Increase Font Size":"增大字号",
"Insert Path":"插入路径",
"Insert Path…":"插入路径…",
"Install Fugue for Agents":"为智能体安装 Fugue",
"Install Update":"安装更新",
"Interface Style":"界面样式",
"Interface style":"界面样式",
"Italic only":"仅斜体",
"Italic text draws upright. Bold uses the font's bold, faked if it has none.":"斜体文本以直立方式绘制。粗体使用字体自带的粗体，若无则模拟生成。",
"Jump to Next Prompt":"跳到下一个提示符",
"Jump to Previous Prompt":"跳到上一个提示符",
"Language":"语言",
"Left Side":"左侧",
"Left sends Alt":"左侧发送 Alt",
"Ligatures":"连字",
"Light":"浅色",
"Light Color Scheme":"浅色配色方案",
"Line Height":"行高",
"Line height":"行高",
"Loading paths…":"正在载入路径…",
"Low":"低",
"Manage Remote Hosts…":"管理远程主机…",
"Manual":"手动",
"Max":"最高",
"Medium":"中",
"Menlo":"Menlo",
"Minimal":"最低",
"Minimize Floating Window":"最小化浮动窗口",
"Minimize Floating Windows":"最小化浮动窗口",
"Mode":"执行方式",
"Move":"移动",
"Move Pane Down":"向下移动窗格",
"Move Pane Left":"向左移动窗格",
"Move Pane Right":"向右移动窗格",
"Move Pane Up":"向上移动窗格",
"Move Pane to New Tab":"将窗格移到新标签页",
"Move Pane to Tab…":"将窗格移到标签页…",
"Move Session Down":"下移会话",
"Move Session Up":"上移会话",
"Move Tab Backward":"向后移动标签页",
"Move Tab Down":"下移标签页",
"Move Tab Forward":"向前移动标签页",
"Move Tab Up":"上移标签页",
"Move Tab to":"将标签页移到",
"Move Tab to New Window":"将标签页移到新窗口",
"Move Tab to…":"将标签页移到…",
"Move pane to tab…":"将窗格移到标签页…",
"Move tab to…":"将标签页移到…",
"Multi-Agent Fusion":"多智能体协同融合",
"Mute Tab":"静音标签页",
"Name (Optional)":"名称（可选）",
"Neither":"都不",
"Never":"从不",
"New":"新建",
"New Floating Pane":"新建浮动窗格",
"New Group":"新建群聊",
"New Local Session":"新建本机会话",
"New Session":"新建会话",
"New Session on":"新建会话于",
"New Session on Host":"在指定主机新建会话",
"New Session on Host…":"在指定主机新建会话…",
"New Tab":"新建标签页",
"New Tab in Session":"在会话中新建标签页",
"New Window":"新建窗口",
"Next Session":"下一个会话",
"No Fugue Server at this address":"这个地址上没有 Fugue Server",
"No Results":"无结果",
"No matching folders":"没有匹配的文件夹",
"No matching options":"没有匹配的选项",
"No matching paths":"没有匹配的路径",
"No matching tabs":"没有匹配的标签页",
"No processes are reporting activity":"没有进程在报告活动",
"No remote hosts configured":"尚未配置远程主机",
"None":"无",
"Normal":"正常",
"Not connected to fugue-server":"未连接到 Fugue Server",
"Notifications":"通知",
"OK":"好",
"Off":"关闭",
"Offline":"离线",
"Offline · Reconnect & create session":"离线 · 自动重连并新建会话",
"On":"开",
"Open":"打开",
"Open Onboarding Session…":"打开新手引导会话…",
"Open Web Shell in Browser":"在浏览器中打开 Web Shell",
"Open in Browser":"在浏览器打开",
"Option Key Behavior":"Option 键行为",
"Or type your own answer…":"或输入自定义回答…",
"Padding":"内边距",
"Page Down":"Page Down",
"Page Up":"Page Up",
"Pane":"窗格",
"Pane Behavior":"窗格行为",
"Pane style":"窗格样式",
"Panes":"窗格",
"Paste":"粘贴",
"Paste into Pane":"粘贴到窗格",
"Path…":"路径…",
"Pinned":"已固定",
"Plan → Code":"方案 → 编码",
"Play sound":"播放声音",
"Prefer generated titles":"优先使用生成的标题",
"Preset or 0–2000 ms…":"预设或 0–2000 ms…",
"Press any shortcut key combination, or Esc to cancel":"按下任意快捷键组合，或按 Esc 取消",
"Preview":"预览",
"Previews are unavailable: this server has no preview port.":"预览不可用：此服务器没有预览端口。",
"Previous Session":"上一个会话",
"Reconnect":"重新连接",
"Reconnecting":"重新连接中",
"Recorded here":"在此录制",
"Refresh Sessions":"刷新会话",
"Relaunch when Idle":"空闲时重启",
"Relay":"转发",
"Relay Loop":"接力闭环",
"Relay to %@ in New Tab":"在新标签页中接力至 %@",
"Relay to %@ in Split Pane":"在分屏中接力至 %@",
"Relay to Agent":"智能体接力",
"Relay to Agent…":"智能体接力…",
"Relay · Continue":"接力推进",
"Reload Config":"重新载入配置",
"Remote Host":"远程主机",
"Remote Hosts":"远程主机",
"Remove Host":"移除主机",
"Rename Pane":"重命名窗格",
"Rename Session":"重命名会话",
"Rename Session…":"重命名会话…",
"Rename Tab":"重命名标签页",
"Rename Tab…":"重命名标签页…",
"Rename Workspace":"重命名工作区",
"Required":"必填",
"Reset Font Size":"重置字号",
"Reset Terminal":"重置终端",
"Reset to Default Shortcut":"重置为默认快捷键",
"Restore Default Title":"恢复默认标题",
"Return Findings to %@":"将结论回传至 %@",
"Review & Verify":"代码审查与测试验证",
"Right Side":"右侧",
"Right sends Alt":"右侧发送 Alt",
"Role: %@":"角色：%@",
"Running":"运行中",
"SSH tunnel exited before connecting":"SSH 隧道在连接前已退出",
"Save":"保存",
"Saved; type to replace":"已保存；输入以替换",
"Scroll Page Down":"向下翻页",
"Scroll Page Up":"向上翻页",
"Scroll terminal up to browse history":"向上滚动终端以查看历史",
"Search":"搜索",
"Search actions…":"搜索操作…",
"Search commands, sessions, and tabs…":"搜索命令、会话和标签页…",
"Secure connection failed":"安全连接失败",
"Select All in Pane":"全选窗格内容",
"Select Theme…":"选择主题…",
"Selection":"选区",
"Selection Background":"选区背景色",
"Selection Foreground":"选区前景色",
"Send Handoff to Sibling Pane (%@)":"发送接力包至相邻窗格 (%@)",
"Sends Alt":"发送 Alt",
"Session":"会话",
"Session name":"会话名称",
"Sessions":"会话",
"Set copy on selection":"设置选中即拷贝",
"Set copy on selection…":"设置选中即拷贝…",
"Settings":"设置",
"Settings…":"设置…",
"Show %@":"显示 %@",
"Show Activity":"显示活动",
"Show Activity by Priority":"按优先级显示活动",
"Show Activity by Session":"按会话显示活动",
"Show Activity in Tabs":"在标签页中显示活动",
"Show Border on Active Pane":"在活动窗格上显示边框",
"Show Each Process in Tabs":"在标签页中显示每个进程",
"Show Next Tab":"显示下一个标签页",
"Show Pane Headers":"显示窗格标题栏",
"Show Previous Tab":"显示上一个标签页",
"Show Sidebar":"显示侧栏",
"Show System Notifications":"显示系统通知",
"Show activity in tabs":"在标签页中显示活动",
"Show system notifications":"显示系统通知",
"Show tab icons":"显示标签页图标",
"Show the running program and its directory instead of titles that shells set. Titles that programs set for themselves, and names you give tabs, still appear.":"显示正在运行的程序及其目录，而不是 shell 设置的标题。程序自行设置的标题以及你为标签页指定的名称仍会显示。",
"Sibling Pane":"同标签页相邻窗格",
"Sidebar Text Size":"侧栏文字大小",
"Sidebar text size":"侧栏文字大小",
"Slow":"慢",
"Socket":"Socket",
"Sound":"声音",
"Split Pane Best Fit":"自动适配拆分窗格",
"Split Pane Down":"向下拆分窗格",
"Split Pane Left":"向左拆分窗格",
"Split Pane Right":"向右拆分窗格",
"Split Pane Up":"向上拆分窗格",
"Split Right":"向右拆分",
"Splits & Focus":"拆分与聚焦",
"Started":"已启动",
"Starting":"启动中",
"Style":"样式",
"Surface":"表面",
"Surface & Content":"表面与内容",
"Switch Session":"切换会话",
"Switch Tab":"切换标签页",
"Sync Card to Feishu":"同步卡片至飞书",
"System":"系统",
"Tab Icon Color":"标签页图标颜色",
"Tab Icon Count":"标签页图标数量",
"Tab style":"标签页样式",
"Tabs":"标签页",
"Tabs Above":"标签页位于顶部",
"Tabs on Left Side":"标签页位于左侧",
"Tabs on Right Side":"标签页位于右侧",
"Terminal":"终端",
"Terminal Font":"终端字体",
"Terminal Font Size":"终端字号",
"That remote host is already saved.":"该远程主机已保存。",
"The network cannot reach this host":"网络无法到达这台主机",
"The relay cannot reach this host":"转发服务器连不到这台主机",
"The token is missing or wrong":"令牌缺失或不正确",
"Theme":"主题",
"This Mac":"此 Mac",
"This Window":"此窗口",
"This relay has no preview port, so pages and files on the computer running Fugue cannot be shown here.":"此转发服务器没有预览端口，无法在这里显示运行 Fugue 的电脑上的页面和文件。",
"Timed out opening SSH tunnel to %@":"建立到 %@ 的 SSH 隧道超时",
"Timed out reaching %@ over SSH":"通过 SSH 连接 %@ 超时",
"Tint with theme":"使用主题着色",
"Titles":"标题",
"To-dos":"待办",
"Toggle Activity":"切换活动",
"Toggle Full Screen":"切换全屏幕",
"Toggle Sidebar":"切换侧栏",
"Toggle Tab Style":"切换标签页样式",
"Toggle Visibility":"切换可见性",
"Transition":"过渡",
"Try Again":"重试",
"Type a line height adjustment in percent":"输入行高调整的百分比",
"Type a new keybinding for “%@” — press Esc to cancel.":"为“%@”输入新的按键绑定，按 Esc 取消。",
"Type a new session name":"输入新的会话名称",
"Type a padding in points":"输入以点为单位的内边距",
"Type a spacing in pixels, or a percentage such as 10%":"输入以像素为单位的间距，或百分比（如 10%）",
"Type a terminal font size":"输入终端字号",
"Type the address, ssh:// login, or socket path":"输入地址、ssh:// 登录信息或 socket 路径",
"Typography":"字体排印",
"Ultra":"极高",
"Unbind from Feishu":"解除飞书话题绑定",
"Unbind from Feishu Group":"从飞书群聊解绑",
"Underline":"下划线",
"Unmute Tab":"取消静音标签页",
"Use Command, Control or Option with a key.":"请将 Command、Control 或 Option 与某个按键组合使用。",
"Use a single-line pane name (max 128 characters)":"请使用单行窗格名称（最多 128 个字符）",
"Use a single-line session name (max 128 characters)":"请使用单行会话名称（最多 128 个字符）",
"Use a single-line tab name":"请使用单行标签页名称",
"Use color for tab icons":"标签页图标使用彩色",
"Use for ":"用于 ",
"Use it for %@ instead?":"改为用于“%@”？",
"Uses only the font's own bold and italic. A font without them draws plain text.":"仅使用字体自带的粗体和斜体。没有这些样式的字体将绘制为普通文本。",
"Vertical Padding":"垂直内边距",
"View":"视图",
"Waiting for you":"等待你操作",
"Window":"窗口",
"Working":"运行中",
"Zoom Pane":"放大窗格",
"activity mode view filter group grouping by priority blocked failed done working idle sidebar tabs":"活动 模式 视图 筛选 分组 按优先级 等待中 出错 失败 已完成 运行中 空闲 侧栏 标签页",
"activity mode view filter group grouping by session sessions sidebar tabs":"活动 模式 视图 筛选 分组 按会话 会话 侧栏 标签页",
"activity mode view filter working waiting attention programs status sidebar tabs":"活动 模式 视图 筛选 运行中 等待中 需要关注 程序 状态 侧栏 标签页",
"animation style motion snappy natural spring off panes sidebar":"动画 样式 风格 动效 干脆 自然 弹簧 关闭 窗格 侧栏",
"appearance light dark system color scheme":"外观 浅色 深色 系统 配色 方案",
"auto balance equalize even split pane resize new create close automatic":"自动 平衡 均分 均匀 拆分 窗格 调整大小 新建 创建 关闭",
"character spacing letter spacing cell width adjust-cell-width tracking":"字符间距 字距 字间距 单元格宽度 宽度 调整 跟踪",
"close kill destroy delete session":"会话 关闭 删除 销毁 结束",
"close other panes kill only keep focused":"关闭其他窗格 结束 仅保留 聚焦",
"close other tabs windows kill only keep":"关闭其他标签页 窗口 结束 仅保留",
"close tab window":"标签页 窗口 关闭",
"collapse fold hide other all sessions sidebar focus":"折叠 收起 隐藏 其他 全部 会话 侧栏 聚焦",
"connected":"已连接",
"connecting":"正在连接",
"copy selection clipboard text terminal":"拷贝 选区 剪贴板 文本 终端",
"create session add":"会话 新建 创建 添加",
"create tab window add":"标签页 窗口 新建 创建 添加",
"cycle session back":"会话 循环 上一个 向后",
"cycle session forward":"会话 循环 下一个 向前",
"cycle tab window back":"标签页 窗口 循环 上一个 向后",
"cycle tab window forward":"标签页 窗口 循环 下一个 向前",
"dark mode theme colour color scheme palette appearance":"深色 模式 主题 颜色 配色 方案 调色板 外观",
"fade inactive panes dim unfocused panes":"淡化 非活跃窗格 变暗 未聚焦 窗格",
"fade panes content inactive windows background window dim":"淡化 窗格 内容 非活跃窗口 后台窗口 变暗",
"failed":"连接失败",
"filter search find type query focus keyboard sidebar activity tabs sessions hosts":"筛选 搜索 查找 输入 查询 聚焦 键盘 侧栏 活动 标签页 会话 主机",
"find search text scrollback highlight":"查找 搜索 文本 回滚记录 高亮",
"font-synthetic-style font-style-bold font-style-italic synthetic pseudo fake faux bold italic oblique slant pixel font regular upright terminal":"font-synthetic-style font-style-bold font-style-italic 合成 伪 仿 粗体 斜体 倾斜 像素字体 常规 直立 终端",
"fugue-server not found on remote host (install at ~/.local/bin/fugue-server)":"远程主机上找不到 fugue-server（请安装到 ~/.local/bin/fugue-server）",
"fugue-server started but socket did not appear":"fugue-server 已启动，但未出现套接字",
"full screen fullscreen enter exit window":"全屏 进入 退出 窗口",
"go to directory folder path cd new tab open navigate":"前往 目录 文件夹 路径 cd 新建标签页 打开 导航",
"highlight focus ring outline border accent active focused pane indicator":"高亮 聚焦 焦点环 轮廓 边框 强调色 活动 聚焦的窗格 指示器",
"hover pointer sloppy mouse focus pane active select":"悬停 指针 鼠标 聚焦 窗格 活动 选择",
"improve text contrast terminal colors readability legibility accessibility":"提升 文本 对比度 终端 颜色 可读性 易读性 辅助功能",
"include idle processes activity filter popup agents ready":"包含 空闲 进程 活动 筛选 弹出 智能体 就绪",
"insert path file folder directory cursor type paste complete browse":"插入 路径 文件 文件夹 目录 光标 输入 粘贴 补全 浏览",
"interface style surface material glass classic system modern":"界面 样式 表面 材质 玻璃 经典 系统 现代",
"interface tint theme colors colours palette themed blended":"界面 色调 主题 颜色 调色板 主题化 混合",
"jump scroll next prompt command mark shell integration down forward":"跳转 滚动 下一个 提示符 命令 标记 Shell 集成 向下 向前",
"jump scroll previous prompt command mark shell integration up back history":"跳转 滚动 上一个 提示符 命令 标记 Shell 集成 向上 返回 历史",
"keyboard key binding bindings keybinding keybindings rebind record hotkey shortcut":"键盘 按键 绑定 按键绑定 重新绑定 录制 热键 快捷键",
"language interface english chinese locale translation":"语言 界面 英文 英语 中文 简体中文 汉语 翻译",
"ligatures font-feature calt liga arrows operators terminal":"连字 font-feature calt liga 箭头 运算符 终端",
"light mode theme colour color scheme palette appearance":"浅色 模式 主题 颜色 配色 方案 调色板 外观",
"line height cell height leading line spacing adjust-cell-height percent":"行高 行距 单元格高度 高度 调整 百分比",
"move tab window reorder left up earlier":"移动 标签页 窗口 重新排序 左 上 靠前",
"move tab window reorder right down later":"移动 标签页 窗口 重新排序 右 下 靠后",
"name":"名称",
"padding x horizontal left right side inset margin gutter terminal pane":"内边距 水平 横向 左 右 两侧 边距 页边距 终端 窗格",
"padding y vertical top bottom inset margin terminal pane status line":"内边距 垂直 纵向 上 下 顶部 底部 边距 页边距 终端 窗格 状态行",
"pane block id identifier copy clipboard target agent capture":"窗格 区块 ID 标识符 拷贝 剪贴板 目标 智能体 捕捉",
"pane block move new window tab detach split":"窗格 区块 移动 新窗口 标签页 分离 拆分",
"pane block move tab window send other existing join":"窗格 区块 移动 标签页 窗口 发送 其他 现有 加入",
"pane close remove terminal":"窗格 关闭 移除 终端",
"pane float floating window dock undock detach overlay pop out tile":"窗格 浮动 浮动窗口 程序坞 取消停靠 分离 叠加 弹出 平铺",
"pane floating window hide show toggle minimize minimise restore taskbar capsule stash scratchpad":"窗格 浮动窗口 隐藏 显示 切换 最小化 恢复 任务栏 胶囊 暂存 草稿",
"pane floating windows all hide show toggle minimize minimise restore taskbar capsule stash scratchpad":"窗格 全部 浮动窗口 隐藏 显示 切换 最小化 恢复 任务栏 胶囊 暂存 草稿",
"pane focus navigate down below":"窗格 聚焦 导航 下",
"pane focus navigate left":"窗格 聚焦 导航 左",
"pane focus navigate right":"窗格 聚焦 导航 右",
"pane focus navigate up above":"窗格 聚焦 导航 上",
"pane focus next forward":"窗格 聚焦 下一个 向前",
"pane focus previous back":"窗格 聚焦 上一个 返回",
"pane header title icon controls chrome split supersplit show hide":"窗格 标题栏 标题 图标 控件 外框 拆分 显示 隐藏",
"pane move swap rearrange down below":"窗格 移动 交换 重新排列 下",
"pane move swap rearrange left":"窗格 移动 交换 重新排列 左",
"pane move swap rearrange right":"窗格 移动 交换 重新排列 右",
"pane move swap rearrange up above":"窗格 移动 交换 重新排列 上",
"pane new create open float floating window terminal overlay popup scratchpad":"窗格 新建 创建 打开 浮动 窗口 终端 叠加 弹出 草稿",
"pane split balance equalize equalise evenly distribute resize layout":"窗格 拆分 平衡 均分 均匀 分布 调整大小 布局",
"pane split terminal divide new above up":"窗格 拆分 终端 分割 新建 上",
"pane split terminal divide new automatic best fit":"窗格 拆分 终端 分割 新建 自动 最佳 适配",
"pane split terminal divide new below down":"窗格 拆分 终端 分割 新建 下",
"pane split terminal divide new left":"窗格 拆分 终端 分割 新建 左",
"pane split terminal divide new right":"窗格 拆分 终端 分割 新建 右",
"pane style density spacing layout":"窗格 样式 密度 间距 布局",
"pane zoom maximize restore terminal":"窗格 放大 最大化 恢复 终端",
"paste clipboard insert text terminal":"粘贴 剪贴板 插入 文本 终端",
"play sounds program activity chime alert audio mute":"播放 声音 程序 活动 提示音 提醒 音频 静音",
"prefer generated titles tab names program title shell title":"优先使用生成的标题 标签页 名称 程序 标题 shell",
"program activity status enable disable tabs notifications badge sound":"程序 活动 状态 启用 停用 禁用 标签页 通知 标记 声音",
"program activity status tab indicators progress working dots badge":"程序 活动 状态 标签页 指示器 进度 运行中 圆点 标记",
"program activity system notifications background agent notify":"程序 活动 系统 通知 后台 智能体 提醒",
"reconnecting":"正在重连",
"reload sync sessions":"重新载入 同步 会话",
"rename pane block name title label":"窗格 区块 重命名 名称 标题 标签",
"rename session name title":"会话 重命名 名称 标题",
"rename tab window name title":"标签页 窗口 重命名 名称 标题",
"scroll page down forward scrollback history":"滚动 翻页 向下 向前 回滚记录 历史",
"scroll page up back scrollback history":"滚动 翻页 向上 返回 回滚记录 历史",
"select all selection text terminal scrollback":"全选 选区 文本 终端 回滚记录",
"session switch jump go":"会话 切换 跳转 前往",
"show each process in tabs activity filter popup panes rows":"在标签页中显示 每个 进程 活动 筛选 弹出 窗格 行",
"show tab icons pane icons number count how many":"显示 标签页图标 窗格图标 数量 个数",
"sidebar collapse expand fold hide show tabs":"侧栏 折叠 收起 展开 隐藏 显示 标签页",
"sidebar text size tab title larger bigger system":"侧栏 文字大小 标签页标题 更大 系统",
"smooth scrolling trackpad terminal history pixel scroll":"平滑滚动 触控板 终端 历史记录 像素 滚动",
"tab style orientation placement view":"标签页 样式 方向 位置 视图",
"terminal cursor blink rate speed interval milliseconds":"终端 光标 闪烁 速率 速度 间隔 毫秒",
"terminal cursor shape block bar underline default":"终端 光标 形状 块 竖条 下划线 默认",
"terminal cursor shape force override ignore application requests":"终端 光标 形状 强制 覆盖 忽略 应用 请求",
"terminal font family typeface typography monospace appearance":"终端 字体 字体族 字型 字体排印 等宽 外观",
"terminal font size point pt text typography larger smaller zoom":"终端 字号 磅 pt 文本 字体排印 更大 更小 放大",
"terminal notifications osc 9 osc 777 programs native":"终端 通知 OSC 9 OSC 777 程序 原生",
"terminal option alt meta escape compose keyboard left right":"终端 option alt meta 转义 组合 键盘 左 右",
"terminal selection automatic copy clipboard mouse":"终端 选区 自动 拷贝 剪贴板 鼠标",
"terminal selection color highlight text fill foreground background fg bg theme cell":"终端 选区 颜色 高亮 文本 填充 前景 背景 前景色 背景色 主题 单元格",
"theme colour color scheme palette appearance":"主题 颜色 配色方案 调色板 外观",
"use color for tab icons colour monochrome tint":"标签页图标 使用颜色 单色 色调",
"“%@” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path":"“%@”不是有效的 HTTP、HTTPS、ssh:// 地址或绝对 socket 路径",
"⇧⌘D":"⇧⌘D",
"⇧⌘G":"⇧⌘G",
"⇧⌘N":"⇧⌘N",
"⇧⌘P":"⇧⌘P",
"⇧⌘W":"⇧⌘W",
"⌃⌘F":"⌃⌘F",
"⌃⌘I":"⌃⌘I",
"⌘D":"⌘D",
"⌘F":"⌘F",
"⌘K":"⌘K",
"⌘N":"⌘N",
"⌘R":"⌘R",
"⌘T":"⌘T",
"⌘W":"⌘W",
"⌥⌘M":"⌥⌘M",
"⌥⌘W":"⌥⌘W",
"简体中文":"简体中文"
/*ZH-END*/};
// Strings only the web client has (the app's table has none of them).
var WEB_ZH={'Show more':'显示更多','Speed':'速度','Speed needs Codex on Fugue’s app-server; this tab runs Codex on its own':'速度需要 Codex 运行在 Fugue 的 app-server 上；这个标签页里的 Codex 是单独运行的','{0} is waiting for your answer':'{0} 在等你回答','Your answer is sent to {0} as a message':'回答会作为一条消息发给 {0}','is kept by the browser; a web page cannot use it.':'已被浏览器占用，网页无法使用。','Count in browser tab title':'在浏览器标签标题中计数','Fit Terminal to Browser':'终端适配浏览器','Follow Desktop Terminal Size':'跟随桌面终端尺寸',
  'More':'更多','Activity':'活动','Model and Effort':'模型与推理强度','Changes and Files':'改动与文件','Open in Terminal':'在终端中打开','Copy Conversation ID':'复制会话 ID',
  'Host':'主机','{0} (new)':'{0}（新会话）','Folder':'文件夹','Select Text':'选择文本','Photo Library':'照片图库','Take Photo':'拍照','Choose Files':'选取文件','Mode':'模式',
  'Settings':'设置','Done':'完成','This Phone':'本机','Appearance':'外观','Behaviour':'行为','Larger Screens':'大屏幕','About':'关于',
  'Applies to this browser only, in the phone layout.':'仅对此浏览器的手机布局生效。','Applies to this browser only, in the desktop layout.':'仅对此浏览器的桌面布局生效。',
  'Reset this browser\'s settings':'重置此浏览器的设置','Text size':'字号','Auto':'自动','Terminal size':'终端尺寸','Fit phone':'适配手机',
  'Follow Mac':'跟随 Mac','Key bar':'按键栏','Standard':'标准','Agent':'智能体','Return key':'回车键','Send & run':'发送并执行','Insert only':'只插入',
  'Newline':'换行','Input mode':'输入方式','Compose':'整句','Direct':'逐键','Keep size when keyboard opens':'弹出键盘时保持尺寸',
  'Keep screen awake':'保持屏幕常亮','Notifications':'通知','Color scheme':'配色方案','Theme':'主题','Cursor':'光标','blinks':'闪烁',
  'steady':'不闪烁','Line height & spacing':'行高与间距','Padding':'内边距','Language':'语言','Confirm multi-line paste':'多行粘贴前确认',
  'Show activity in tabs':'在标签页中显示活动','Tab style':'标签页样式','Pane style':'窗格样式','Pane headers':'窗格标题栏',
  'Terminal font size':'终端字号','Reset this phone\'s settings':'重置本机设置','Send Diagnostics':'发送诊断','Sending…':'正在发送…','Sent {0}':'已发送 {0} 条',
  'Could not send':'发送失败','Nothing recorded yet':'还没有记录','Line height':'行高','Character spacing':'字符间距',
  'Horizontal':'水平','Vertical':'垂直','Style':'样式','Blink':'闪烁','Above':'上方','Left Side':'左侧','Right Side':'右侧',
  'Comfortable':'宽松','Compact':'紧凑','Scrollback':'回滚记录',
  'Only in the Fugue app':'仅在 Fugue App 中可用','%@ is not installed on this Mac.':'这台 Mac 上没有安装 %@。',
  '↑↓ navigate · ⇥ complete · ⏎ insert':'↑↓ 导航 · ⇥ 补全 · ⏎ 插入',
  'Tab':'标签页','By Priority':'按优先级','By Session':'按会话','Themes appear once the Fugue app has connected to this server.':'Fugue App 连接到此服务器后才会显示主题。',
  // Agents mode (internally Deck mode): conversation (the wording of Fugue Agents, on a Chinese page).
  'Collapse':'收起','{0} files':'{0} 个文件','Show the other {0} lines':'显示其余 {0} 行','Show all of it':'显示全部','Collapse ({0} more lines not shown)':'收起（其余 {0} 行未显示）',
  '{0} more lines not shown':'其余 {0} 行未显示','Subagent steps':'子代理过程','{0} tool calls':'{0} 次工具','first {0} steps not shown':'前 {0} 步未显示',
  'running':'运行中','Reading…':'读取中…','Could not read it; tap to try again':'读取失败，点按重试','Copy this message':'复制这条消息','Copy this reply':'复制这条回复','Quote':'引用',
  'Quote in the next message (only the selected part when text is selected)':'引用到下一条消息（选中了文字时只引用选中的部分）',
  'Load earlier records':'加载更早的记录','Loading earlier records…':'正在加载更早的记录…','Thinking…':'思考中','Resume goal':'继续目标',
  'Close':'关闭','Actual size':'实际大小','Fit to window':'适应窗口','Compacting context…':'正在压缩上下文…',
  '{0} agent(s)':'{0} 个 agent','{0} shell(s)':'{0} 个 shell','{0} task(s)':'{0} 个任务',', ':'、','task':'任务','{0} more':'还有 {0} 项',
  'Waiting for {0} background agent(s) to finish':'等待 {0} 个后台 agent 完成',' ({0} more background task(s))':'（另有 {0} 个后台任务）',
  '{0} finished its turn; {1} still running in the background':'{0} 本轮已结束，后台仍有 {1} 在运行','{0} running in the background':'后台 {0} 运行中',
  'Waiting for agents':'等待 agent 完成','Turn finished':'本轮已结束','{0} in the background':'后台 {0} 个',
  '{0} finished its own step and waits for the background agents before it goes on':'{0} 自己这一步已完成，正在等后台 agent 跑完再继续',
  'When these tasks finish, {0} is told and may go on working':'这些任务完成时，{0} 会收到通知并可能继续工作',
  '{0} is working; these tasks run beside it in the background':'{0} 在工作，这些任务在后台同时运行',
  'a subagent started by the subagent above':'由上一个 subagent 启动的 subagent','View the whole run':'查看完整过程',
  'Ended':'已结束','Task':'任务','Expand':'展开','Close (Esc)':'关闭 (Esc)','Go to the latest':'到最新',
  'No steps recorded yet':'还没有记录任何步骤','Scroll to the bottom':'滚动到底部','Switched this tab from {0} to {1}; above is the conversation before the switch':'已在此 Tab 从 {0} 切换到 {1}，上方是切换前的对话记录','No structured conversation yet; showing the terminal live':'当前会话尚未产生结构化对话，已实时接入终端缓冲','Waiting for output…':'等待输出…','Show all':'展开全部','Collapse the quote':'收起引用','Show the whole quote':'展开整段引用','No steps recorded':'没有记录到步骤','Cannot show the image: {0}':'无法显示图片：{0}',
  // Agents mode (internally Deck mode; the wording of Fugue Agents). The mode's own name: Agents, 对话.
  'Agents':'对话','Working':'工作中','Message':'消息','No agents running':'没有正在运行的智能体','This Mac':'本机','Waiting for you':'等你回复','Failed':'失败',
  'Copy':'复制','Copied':'已复制','Thinking':'正在思考','Thought':'思考','Show {0} more steps':'展开其余 {0} 步','Collapse {0} steps':'收起中间 {0} 步',
  '[{0} images]':'[{0} 张图片]','Queued: {0} takes it after the current step':'排队中，{0} 完成当前步骤后处理',
  'Start a coding agent in Terminal mode; its conversation shows here.':'在终端模式中启动编程智能体后，它的对话会显示在这里。',
  'Could not read the conversation':'无法读取对话','Could not show the conversation':'无法显示这段对话','Loading…':'加载中…','Show earlier messages ({0})':'显示更早的消息（{0}）',
  'Goal active':'Goal 进行中','Goal paused':'Goal 已暂停','Goal complete':'Goal 已完成','The agent asks for approval':'智能体请求授权',
  '{0} is asking a question in the terminal.':'{0} 在终端里提了一个问题。','Answer in Terminal':'到终端回答',
  'Queue a message for when the agent is done':'输入消息，智能体完成当前步骤后处理','Ask anything':'随便问点什么','Stop':'停止','Send':'发送','Not sent':'未发送','the terminal’s input box holds unsent text':'终端输入框里有未发送的文字','the agent is working, or its input box holds text':'智能体正在工作，或者输入框里有文字',
  // Agents mode (internally Deck mode): chrome, composer, sidebar (the wording of Fugue Agents).
  'Accept Edits':'Accept Edits','Accepts file edits by itself; commands still ask':'自动接受文件修改，命令仍需确认','Add Images or Files…':'添加图片或文件…','Add Remote Host…':'添加远程主机…',
  'Adds a remote host over HTTP / WebSocket or a relay link':'通过 HTTP / WebSocket 或 Relay 配对链接接入远端主机','Answers are typed into {0}’s picker in the terminal':'回答会输入到终端里 {0} 的选择器','Ask anything. @ references files':'随便问点什么。@ 引用文件','Ask anything. @ references files, / runs commands':'随便问点什么。@ 引用文件，/ 使用命令',
  'Attachments are still uploading':'附件还在上传','Back to the parent folder':'返回上一级','Binary file changed':'二进制文件已变更','Bypass':'Bypass',
  'Cancel the switch and keep using {0}':'取消切换，继续使用当前 {0} 会话','Can’t switch model or effort while the agent runs; pick another agent’s model instead':'运行中不能切换模型和推理强度；可在列表里换用其他 Agent 的模型','Carry a summary':'携带摘要','Changes':'Changes',
  'Choose an Agent':'选择 Agent','Choose an option or write an answer for every question':'每个问题都要选一个选项或写下回答','Choose any':'可多选','Clear Filter':'清除筛选',
  'Close Pane':'关闭窗格','Close Session':'关闭会话','Close Session “{0}”':'关闭会话「{0}」','Close Tab':'关闭标签页',
  'Close This Tab':'关闭当前标签页','Commands…':'命令…','Commands… (clears the field first)':'命令…（先清空输入框）','Connect to a Remote Fugue Server':'连接远端 Fugue Server',
  'Connecting…':'正在连接…','Context handoff':'上下文交接','Context used {0} / {1} ({2}%)':'上下文已用 {0} / {1}（{2}%）','Context used {0} tokens':'上下文已用 {0} tokens',
  'Conversations on {0} take attachments once its Fugue Server is updated':'更新 {0} 上的 Fugue Server 后，那里的对话才能添加附件','Copy Link':'复制链接','Copy Web Shell Link':'复制 Web Shell 链接','Copy Working Directory':'复制工作目录',
  'Copy path':'复制路径','Could not read the changes':'读不到变更','Could not start the agent':'没能启动 Agent','Creates a new session and opens its first agent tab':'创建全新工作区 Session 并自动打开首个 Agent 选择标签',
  'Current':'当前','Default':'默认','Double-click to name the new tab':'双击可自定义新标签名称','Double-click to rename this conversation':'双击可重命名当前对话',
  'Edit':'编辑','Edit Host…':'编辑主机…','Enter a Path…':'输入路径…','Files':'Files',
  'Files Changed This Session':'本次改动的文件','Filter':'筛选','Filter changed files…':'过滤变更文件…','Filter this folder…':'过滤当前目录…',
  'Finished':'已完成','Focus in Terminal':'在 Terminal 中聚焦','Focus on one conversation':'专注单对话阅读与编辑视图','Folder path copied':'已复制目录路径',
  'Git changes and the workspace’s files':'切换 Git Changes 与工作区文件树','Interrupt sent (Ctrl+C)':'已发送中断信号 (Ctrl+C)','Link copied':'已复制链接','Manual':'Manual',
  'Mode unknown':'模式未知','Move Session Down':'下移会话','Move Session Up':'上移会话','Move Tab Down':'下移标签页',
  'Move Tab To':'将标签页移到','Move Tab Up':'上移标签页','Mute Tab':'静音标签页','New Agent':'新建 Agent',
  'New Agent Conversation':'新建 Agent 对话','New Conversation':'新建对话','New Session on Host':'在指定主机新建会话','New Session on {0}':'新建会话于 {0}',
  'New Tab':'新建标签页','New Tab (Choose an Agent)':'新建 Tab（选择 Agent）','New Tab in Session':'在会话中新建标签页','New Tab in This Session':'在当前 Session 新建 Tab',
  'New {0} conversation':'新的 {0} 对话','Next Question':'下一题','No changes':'没有改动','No matching conversations or commands':'没有匹配的对话或命令',
  'No matching model':'未找到匹配的模型','No matching tabs':'没有匹配的标签页','No matching threads':'无匹配线程','No processes are reporting activity':'没有进程在报告活动',
  'Not connected to the server yet':'尚未连接到服务端','Offline':'离线','Open Folder':'打开文件夹','Open in Browser':'在浏览器中打开',
  'Open in Side Panel':'在侧边栏打开','Opens a tab in this session and picks a coding agent':'在当前 Session 下新建一个标签页并选择 Coding Agent','Or type your own answer…':'或者输入自己的回答…','Pasted image':'粘贴的图片',
  'Path copied':'已复制路径','Permission mode (from the next turn)':'权限模式（随下一轮生效）','Pinned':'已置顶','Plan':'Plan',
  'Plugin':'插件','Preview':'Preview','Quoting my earlier message':'引用我之前的消息',
  'Quoting {0}’s message':'引用 {0} 的消息','Reasoning effort':'推理深度','Recent Folders':'最近的文件夹','Reconnect':'重新连接',
  'Reference a File or Folder…':'引用文件或文件夹…','Reference all ({0})':'全部引用（{0} 个）','Reference files or changes, or use commands (or type @ or /)':'引用文件、改动或使用命令（也可直接输入 @ 或 /）','Reference this file in the composer':'引用此文件到输入框',
  'Release to add as attachments':'松开以添加附件','Reload the Inspector':'刷新检查器','Remove Host':'移除主机','Remove quote':'移除引用','Remove {0}':'移除 {0}',
  'Rename Session “{0}”…':'重命名会话「{0}」…','Rename Session…':'重命名会话…','Rename Tab…':'重命名标签页…','Renamed to “{0}”':'已重命名为「{0}」',
  'Researches and plans only, changes no files':'只调研和规划，不改动文件','Running':'运行中','Safe actions pass by themselves; only risky ones ask':'安全的操作自动通过，有风险的才问','Search all models…':'搜索全部模型…',
  'Search conversations, projects or run a command…':'搜索对话、项目或运行命令…','Send Now':'立即发送','Sent now':'已立即发送','Session renamed to “{0}”':'已将 Session 重命名为「{0}」',
  'Show the remaining {0} lines…':'显示剩余 {0} 行…','Show/Hide the Diff and Files Panel':'显示/隐藏右侧 Diff 与文件面板','Show/Hide the Sidebar':'展开/收起左侧边栏','Skip':'跳过',
  'Skips every approval: runs commands and edits files directly':'跳过所有审批，直接执行命令和修改文件','Starting':'启动中','Starts a new agent tab quickly':'快速开始新的 Agent 标签页',
  'Stops the current reply, then ':'发送后停止当前回复，','Submit Answers':'提交回答','Switch Claude Code’s permission mode (Shift+Tab)':'切换 Claude Code 的权限模式（Shift+Tab）','Switch agent and model · effort and permissions':'切换 Agent 与模型 · 推理深度与权限',
  'Switch to Dark Appearance':'切换为深色外观 (Dark)','Switch to Light Appearance':'切换为浅色外观 (Light)','Switched this tab to {0}':'已在当前 Tab 切换至 {0}','Switches this tab to {0} on send; the conversation so far stays':'发送后在当前 Tab 切换至 {0}，之前的对话记录会保留',
  'Switching this tab to {0}':'正在当前 Tab 切换至 {0}','Switching…':'切换中…','Syncing the thread’s context…':'正在同步线程上下文…','The agent is not holding a queue to send now':'智能体现在没有可立即发送的排队消息',
  '{0} was interrupted; this message has not been sent':'{0} 已中断，这条消息还没发出','{0} did not take the message; it is still waiting':'{0} 没有接收这条消息，它还在等待',
  'The server did not answer, so this message may or may not have been sent. Check the conversation before sending it again':'没有收到服务器的回应，这条消息可能发出去了，也可能没有。请先看一眼对话，再决定要不要重发',
  'This message may not have been sent: it is still in the terminal’s input box. Check it in the terminal':'这条消息可能没发出去，还留在终端的输入框里，请到终端里确认',
  'The terminal’s input box holds unsent text; Enter would send it too, so nothing was sent':'终端输入框里有未发送的内容，Enter 会把它一起发出，所以没有发送',
  'Another message goes before this one; send that one first':'前面还有一条排队消息，请先发送那一条','{0} is working again and takes the message after this turn':'{0} 又开始工作了，会在这一轮结束后处理这条消息',
  'The agent is waiting for your confirmation':'Agent 正在等待你的确认','The current model uses its default reasoning':'当前模型使用默认推理策略','The folder does not exist on {0}':'文件夹在 {0} 上不存在','The terminal is not on this question (it may have been answered there); answer in the terminal':'终端里没有停在这个问题上（可能已经在终端里选过），请在终端里回答',
  'The terminal’s queue could not be taken back; edit it in the terminal':'没能取回终端里排队的消息，请在终端里编辑','This Web Shell was opened here: closing it ends this page’s session.':'当前网页终端就是从这里打开的，关闭后网页会话结束，需要从飞书重新打开。','This folder is not a Git repository':'当前目录不是 Git 仓库','This model has no extra effort levels':'此模型无额外推理档位',
  'This terminal can’t be driven remotely; answer in the terminal':'这个终端不能远程操作，请在终端里回答','Thread closed':'已关闭线程','Toggle the Changes and Files Panel':'切换右侧变更与文件面板','Type a task below; @ references files, / runs commands.':'在下方输入任务，输入 @ 引用文件，或 / 使用命令。',
  'Unmute Tab':'取消静音标签页','Waiting':'等待中','Waiting for approval':'等待授权确认','Waiting for you to act':'等待你操作',
  'What should we do in':'要在','?':'里做些什么？','Window chrome, code highlighting and diff colours follow':'同步调整窗口 Chrome、代码块高亮与 Diff 配色','Working directory copied':'已复制工作目录',
  'Working folder':'工作文件夹','Working tree clean · {0}':'工作区干净 · {0}','Switch to a repository folder and the changed files and their line diffs show here.':'切换到代码仓库目录后，这里会实时展示变更文件和行级 Diff。','Write another (it is chosen too)…':'另外写一个（会一起选上）…','You confirm every tool call':'每个工具调用都要你确认',
  'changed':'已改动','now':'now','{0} changed files':'{0} 文件','{0} is asking in the terminal':'{0} 在终端里提问',
  '{0} is larger than 12 MB':'{0} 超过 12 MB','↑↓ choose · ↵ run · {0} items':'↑↓ 选择 · ↵ 执行 · {0} 项','Show Activity':'显示活动','Hide Activity':'隐藏活动',
  'Command Palette':'命令面板','Unpin':'取消置顶','Pin Tab':'置顶标签页','Interrupt the current task':'中断当前任务',
  'Switch and send':'切换并发送','Tab name':'标签名称','Session name':'Session 名称','Conversation title':'对话标题',
  'Tab title':'标签标题','Built-in':'内置','Personal':'个人','Project':'项目',
  'Expand All Diffs':'展开全部 Diff','Collapse All Diffs':'折叠全部 Diff','Switch to Horizontal Scrolling':'切换为水平滚动','Switch to Line Wrapping':'切换为自动换行',
  'Copy Image':'复制图片','Copy File Contents':'复制文件内容','Close Preview':'关闭预览','Preview the whole file':'预览完整文件',
  'This folder is empty':'目录为空','No matching files':'没有匹配的文件','Auto mode':'Auto','Collapse the Sidebar':'收起侧边栏',
  'Expand the Sidebar':'展开侧边栏','Expand This Session':'展开 Session','Collapse This Session':'折叠 Session','Create a New Session':'新建 Session',
  // Agents mode (internally Deck mode): the cards over the composer, the model picker, sheets (the
  // wording of Fugue Agents).
  'By the way':'顺便问','Remove this card':'移除这张卡片',
  'Answering…':'回答中…','The answer shows here once this turn is over; the terminal has it sooner':'本轮结束后显示回答，可先在终端里查看','The answer shows here after the conversation’s first message; the terminal has it sooner':'主对话发出第一条消息后显示回答，可先在终端里查看',
  '{0} takes side questions only after the conversation’s first message; ask it again then':'{0} 要等主对话发出第一条消息后才能顺便问，之后再问一次',
  'Ask on…':'继续问…','Ask on in the side chat':'在这段顺便问里继续问','Close, here and in the terminal':'关闭，终端里的也一起关闭','The agent is waiting for you to handle something; close this once that is done':'Agent 正在等你确认，处理完才能关闭终端里的这段顺便问','The side chat in the terminal could not be closed; close it there':'没能关闭终端里的这段顺便问，请到终端里关闭',
  'Not sent: this side chat is closed in the terminal':'终端里的这段顺便问已经关闭，没有发送','The agent is waiting for you to handle something; ask on once that is done':'Agent 正在等你确认，处理完再继续问','Not sent: the side chat’s input box in the terminal could not be used':'没能把内容输入到终端的 /btw 输入框，没有发送','Not sent: the agent did not take it, and it still stands in the side chat’s input box in the terminal':'Agent 没有接收，内容还在终端的 /btw 输入框里，没有发出','It may not have been sent: look at the terminal before you send it again':'没能确认是否发出，请先看一下终端再重发','The answer only shows in this tab’s terminal':'回答只显示在这个标签页的终端里','The answer panel closed before Fugue Agents read the answer':'回答面板在 Fugue Agents 读到回答前关闭了','Claude gave no answer; ask it again':'Claude 没有给出回答，可以再问一次','{0} gave no answer; ask it again':'{0} 没有给出回答，可以再问一次',
  'The answer is longer than the terminal panel; this is the part read so far':'回答比终端面板长，这里是已读到的部分','All Done':'全部完成','To-dos':'待办',
  'View Change History':'查看变更记录','To-do Change History':'待办变更记录','This tab has no to-dos':'这个标签页没有待办',
  'No changes in this session yet':'这次会话里还没有变更','Could not read the change history: {0}':'读不到变更记录：{0}','Added':'新增',
  'Removed':'移除','Completed':'完成','Started':'开始',
  'Cancelled':'取消','Reopened':'重新打开','Execution Plan':'执行计划',
  'Agent is asking whether to trust this folder':'Agent 在询问是否信任这个文件夹','Agent has new or changed hooks waiting for review':'Agent 有新的或改过的 hooks 等待审查','Agent has an update available':'Agent 有可用的更新',
  'Agent paused this session':'Agent 暂停了这个会话','Agent is waiting for you to choose':'Agent 在等你选择','Agent is asking for your permission':'Agent 请求你的授权','Details':'详情',
  'The options match the terminal’s; Fugue Agents presses the matching key for you.':'选项和终端里的一致，Fugue Agents 会替你按下对应的键。','Fugue Agents won’t choose for you; a click selects the same item in the terminal.':'Fugue Agents 不会替你自动选择；点一下会在终端里选中同一项。','This is a safety confirmation; Fugue Agents won’t choose for you. The options match the terminal’s.':'这是安全确认，Fugue Agents 不会替你自动选择；选项和终端里的一致。',
  'The prompt in the terminal has changed; choose in the terminal':'终端里的提示已经变了，请在终端里选择','This terminal can’t be driven remotely; choose in the terminal':'这个终端不能远程操作，请在终端里选择','Could not send the keys: {0}':'发送按键失败：{0}',
  'Requests to run a terminal command':'请求执行终端命令','Requests to change workspace files':'请求修改工作区文件','Requests permissions outside the sandbox':'请求沙箱之外的权限',
  'Write {0}':'写入 {0}','Read {0}':'读取 {0}','File system access':'文件系统访问',
  'Network access':'访问网络','Network (off)':'网络（关闭）','Extra permissions':'额外权限',
  'Run a command':'执行命令','Granted folder: {0}':'授权目录：{0}','Apply a file patch':'应用文件补丁变更',
  'Allow Once':'允许一次','Allow for This Session':'本会话允许','Decline':'拒绝',
  'Or type a custom reply…':'或者输入自定义回复…','Submit Reply':'提交回复','Authorization failed: {0}':'授权失败：{0}',
  'another conversation':'另一个会话','{0} and {1} other conversations':'{0} 等 {1} 个会话','{0} has {1} unsent quotes':'{0}有 {1} 条未发送的引用',
  'Quote Here':'引用到这里','Move these quotes here and send them with this message to the current agent':'把这些引用移到这里，随这条消息一起发给当前的 agent','Discard these quotes':'丢弃这些引用',
  'This is not a folder on {0}':'这不是 {0} 上的文件夹','Can’t read this folder on {0}':'无法读取 {0} 上的这个文件夹','{0} does not exist on {1}. You can create it and open it, or change the path; the message in the composer stays.':'{0} 在 {1} 上不存在。可以创建它再打开，或者换一个路径；输入框里的消息会保留。',
  '{0} exists on {1} but is not a folder. Change the path; the message in the composer stays.':'{0} 在 {1} 上存在，但不是文件夹。请换一个路径；输入框里的消息会保留。','{0} on {1} can’t be read. Change the path; the message in the composer stays.':'{0} 在 {1} 上没有读取权限。请换一个路径；输入框里的消息会保留。','Cancel':'取消',
  'Change Path':'修改路径','Create and Open':'创建并打开','Creating…':'创建中…',
  'Couldn’t create {0} on {1}: {2}':'无法在 {1} 上创建 {0}：{2}','Path on {0}':'{0} 上的路径','Tab completes, Return confirms, Esc cancels. ~ is the home folder on {0}.':'Tab 补全，Return 确定，Esc 取消。~ 是 {0} 上的主目录。',
  'OK':'确定','Requested to interrupt the current turn':'已请求中断当前轮次','Type a follow-up to steer it live; Esc interrupts':'输入补充指令可实时引导，Esc 中断',
  'Switch this tab to {0} and send the message':'在当前 Tab 切换至 {0} 并发送消息','Steer: add guidance to the running turn':'Steer：向当前执行中的轮次追加引导','Send (Enter) · New line':'发送 (Enter) · 换行',
  '{0} is waiting for you to handle “{1}”; choose above first. The message is still in the composer':'{0} 正在等待你处理「{1}」，先在上方选择，消息还在输入框里','The terminal’s input box holds unsent text, and Fugue Agents couldn’t clear it, so nothing was sent to keep the two apart':'终端输入框里有未发送的内容，Fugue Agents 没能清空它；为免两段拼在一起，没有发送','{0} couldn’t switch the model first; the message wasn’t sent and is back in the composer':'{0} 没能先切换模型，这条消息没有发出，已放回输入框',
  '{0} is waiting for you to handle “{1}”; choose above first. {2} was not typed':'{0} 正在等待你处理「{1}」，先在上方选择；没有输入 {2}',
  'The terminal’s input box holds unsent text, and Fugue Agents couldn’t clear it, so {0} was not typed to keep the two apart':'终端输入框里有未发送的内容，Fugue Agents 没能清空它；为免两段拼在一起，没有输入 {0}',
  '{0} couldn’t switch the model first; {1} was not typed':'{0} 没能先切换模型，没有输入 {1}',
  'Switching the model failed: {0}':'切换模型失败：{0}','Switches {0} as soon as it is idle':'{0} 空闲后立即切换','{0} can’t switch model or effort while it runs; pick another agent’s model in the list':'{0} 运行中不能切换模型和推理强度；可在列表里换用其他 Agent 的模型',
  'Favourite Models':'已收藏模型','Refresh the list of models this Mac’s CLIs offer':'刷新本机 CLI 可用模型列表','Refresh the model list':'刷新模型列表',
  '{0} (CLI default)':'{0} (CLI 默认)','No favourite models yet; click a star to add one':'暂无收藏模型，点击星标加入常用','Remove from Favourites':'取消收藏',
  'Add to Favourites':'收藏此模型','Collaboration mode':'协作模式','Plan mode':'Plan 规划',
  'Plan mode: propose a plan and wait for confirmation before changing anything':'开启 Plan 模式：先给出实现方案等待确认再改动','Plan collaboration mode is on (plans only, changes nothing directly)':'Plan 协作规划模式已开启（只规划不直接改动）','Turn on Plan collaboration mode':'开启 Plan 协作规划模式',
  'Allow This Host to Control This Mac’s Terminals':'允许此主机控制本 Mac 的终端','{0} may now view and type into this Mac’s terminals with fugue --host mac':'已允许 {0} 用 fugue --host mac 查看并输入本 Mac 的终端','{0} can no longer control this Mac’s terminals':'{0} 不再能控制本 Mac 的终端',
  'Change failed: {0}':'修改失败：{0}','Referenced {0}':'已引用 {0}','Click to copy: {0}':'点击复制：{0}'};
var core={zh:false};
function T(s){return core.zh&&(ZH[s]||WEB_ZH[s])?(ZH[s]||WEB_ZH[s]):s;}
// In a Chinese interface a command is also found by its keywords' translation and its English
// title (PaletteSearch.localizedKeywords).
function localizedKeywords(title,keywords){
  if(!core.zh)return keywords;
  return keywords.concat(keywords.map(T),[title]);
}

// ── The root list: the desktop's commands that work in a browser or through the server, in the
// desktop's order. Left out (and why) is listed in the report and in the commit message. ──
// [pin, title, shortcut, section, staysOpen]; a title of two strings is a toggle (off, on).
var ROOT=[
  ['changeSession','Change Session…','⌘K'],
  ['renameWorkspace','Rename Session','',null,1],
  ['renameTab','Rename Tab','',null,1],
  ['newSession','New Session','⇧⌘N'],
  ['newSessionOnHost','New Session on Host…','⌥⇧⌘N',null,1],
  ['newLocalSession','New Local Session',''],
  ['addRemoteHost','Add Remote Host…','',null,1],
  ['editRemoteHost','Edit Remote Host…','',null,1],
  // The app opens Settings › Remote Hosts; the web shows the hosts on a page of its own.
  ['manageRemoteHosts','Manage Remote Hosts…','',null,1],
  ['newTab','New Tab','⌘T'],
  ['goToDirectory','Go to Directory…','⇧⌘G',null,1],
  ['previousTab','Show Previous Tab','⌃⇧⇥'],
  ['nextTab','Show Next Tab','⌃⇥'],
  ['moveTabLeft','Move Tab Backward','⌃⇧⇞'],
  ['moveTabRight','Move Tab Forward','⌃⇧⇟'],
  ['moveTabTo','Move Tab to…','',null,1],
  ['closeTab','Close Tab','⌥⌘W'],
  ['closeOtherTabs','Close Other Tabs',''],
  ['previousSession','Previous Session',''],
  ['nextSession','Next Session',''],
  ['refreshSessions','Refresh Sessions','⌘R'],
  ['collapseOtherSessions','Collapse Other Sessions',''],
  ['closeSession','Close Session',''],
  ['toggleFullScreen',['Enter Full Screen','Exit Full Screen'],'⌃⌘F'],
  ['splitLeft','Split Pane Left','⇧⌘←','Pane'],
  ['splitColumns','Split Pane Right','⌘D','Pane'],
  ['splitUp','Split Pane Up','⇧⌘↑','Pane'],
  ['splitRows','Split Pane Down','⇧⌘D','Pane'],
  ['splitBestFit','Split Pane Best Fit','⌘↩','Pane'],
  ['floatPane',['Float Pane','Dock Pane'],'⌥⌘↩','Pane'],
  ['minimizeFloating','Minimize Floating Window','⌥⌘M','Pane'],
  ['minimizeAllFloating','Minimize Floating Windows','⌥⇧⌘↩','Pane'],
  ['zoomPane','Zoom Pane','⇧⌘↩','Pane'],
  ['focusPaneDirection.0','Focus Pane Left','⌥⌘←','Pane'],
  ['focusPaneDirection.1','Focus Pane Right','⌥⌘→','Pane'],
  ['focusPaneDirection.2','Focus Pane Up','⌥⌘↑','Pane'],
  ['focusPaneDirection.3','Focus Pane Down','⌥⌘↓','Pane'],
  ['previousPane','Focus Previous Pane','⌘[','Pane'],
  ['nextPane','Focus Next Pane','⌘]','Pane'],
  ['movePaneDirection.0','Move Pane Left','⌥⇧⌘←','Pane'],
  ['movePaneDirection.1','Move Pane Right','⌥⇧⌘→','Pane'],
  ['movePaneDirection.2','Move Pane Up','⌥⇧⌘↑','Pane'],
  ['movePaneDirection.3','Move Pane Down','⌥⇧⌘↓','Pane'],
  ['movePaneToNewTab','Move Pane to New Tab','','Pane'],
  ['movePaneToTab','Move Pane to Tab…','','Pane',1],
  ['balanceSplits','Balance Splits','','Pane'],
  ['closePane','Close Pane','⌘W','Pane'],
  ['closeOtherPanes','Close Other Panes','','Pane'],
  ['find','Find…','⌘F','Pane'],
  ['jumpToPreviousPrompt','Jump to Previous Prompt','⌘↑','Pane'],
  ['jumpToNextPrompt','Jump to Next Prompt','⌘↓','Pane'],
  ['insertPath','Insert Path…','⌃⌘I','Pane',1],
  ['copyPaneID','Copy Pane ID','','Pane'],
  ['clearTerminal','Clear Terminal','','Pane'],
  ['resetTerminal','Reset Terminal','','Pane'],
  ['copyFromPane','Copy from Pane','','Pane'],
  ['pasteIntoPane','Paste into Pane','','Pane'],
  ['selectAllInPane','Select All in Pane','','Pane'],
  ['renamePane','Rename Pane','','Pane',1],
  ['agentRelay','Relay to Agent…','⌥⌘R','Pane',1],
  ['newFloatingPane','New Floating Pane','','Pane'],
  ['scrollFocusedPageUp','Scroll Page Up','','Pane'],
  ['scrollFocusedPageDown','Scroll Page Down','','Pane'],
  ['subpage.theme','Change Theme','',null,1],
  ['subpage.interfaceStyle','Change Interface Style','',null,1],
  ['toggleTintWithTheme',['Tint with theme','Tint with theme'],''],
  ['choice.terminalFont','Change Terminal Font','',null,1],
  ['choice.fontSize','Change Terminal Font Size','',null,1],
  ['choice.selectionForeground','Selection Foreground','',null,1],
  ['choice.selectionBackground','Selection Background','',null,1],
  ['choice.copyOnSelection','Set copy on selection','',null,1],
  ['toggleLigatures',['Enable Terminal Font Ligatures','Disable Terminal Font Ligatures'],''],
  ['choice.boldItalic','Change Bold and Italic Style','',null,1],
  ['subpage.cursorStyle','Change Cursor Style','',null,1],
  ['subpage.optionKey','Change Option Key Behavior','',null,1],
  ['toggleForceCursor',['Enable Force Cursor Style','Disable Force Cursor Style'],''],
  ['choice.blinkInterval','Change Cursor Blink Interval','',null,1],
  ['paneStyle.comfortable','Comfortable Pane Style',''],
  ['paneStyle.compact','Compact Pane Style',''],
  ['autobalanceSplits',['Enable Autobalance Splits','Disable Autobalance Splits'],''],
  ['toggleFocusFollowsMouse',['Enable Focus Follows Mouse','Disable Focus Follows Mouse'],''],
  ['toggleActiveBorder',['Show Border on Active Pane','Hide Border on Active Pane'],''],
  ['tabStyle.above','Tabs Above',''],
  ['tabStyle.left','Tabs on Left Side',''],
  ['tabStyle.right','Tabs on Right Side',''],
  ['toggleTextContrast',['Enable Text Contrast Correction','Disable Text Contrast Correction'],''],
  ['toggleSplitHeaders',['Show Pane Headers','Hide Pane Headers'],''],
  ['choice.tabIconCount','Change Tab Icon Count','',null,1],
  ['choice.tabIconColor','Change Tab Icon Color','',null,1],
  ['choice.sidebarTextSize','Change Sidebar Text Size','',null,1],
  ['choice.animationStyle','Change Animation Style','',null,1],
  ['choice.language','Change Language','',null,1],
  ['choice.inactiveFade','Change Inactive Pane Fade','',null,1],
  ['toggleFadeInactiveWindows',['Enable Fade Panes for Inactive Windows','Disable Fade Panes for Inactive Windows'],''],
  ['choice.lightTheme','Change Light Theme','',null,1],
  ['choice.darkTheme','Change Dark Theme','',null,1],
  ['choice.characterSpacing','Change Character Spacing','',null,1],
  ['choice.lineHeight','Change Line Height','',null,1],
  ['choice.horizontalPadding','Change Horizontal Padding','',null,1],
  ['choice.verticalPadding','Change Vertical Padding','',null,1],
  ['toggleSmoothScrolling',['Enable Smooth Scrolling','Disable Smooth Scrolling'],''],
  ['toggleGeneratedTitles',['Enable Prefer Generated Titles','Disable Prefer Generated Titles'],''],
  ['toggleActivityInTabs',['Show Activity in Tabs','Hide Activity in Tabs'],''],
  ['toggleSystemNotifications',['Show System Notifications','Hide System Notifications'],''],
  ['toggleActivitySounds',['Enable Activity Sounds','Disable Activity Sounds'],''],
  ['toggleIdleProcesses',['Include Idle Processes in Activity','Exclude Idle Processes from Activity'],''],
  ['toggleProcessesInTabs',['Show Each Process in Tabs','Hide Each Process in Tabs'],''],
  ['status.working','Change Working Status','',null,1],
  ['status.blocked','Change Blocked Status','',null,1],
  ['status.error','Change Error Status','',null,1],
  ['status.done','Change Done Status','',null,1],
  ['toggleTerminalNotifications',['Enable Terminal Notifications','Disable Terminal Notifications'],''],
  ['toggleSidebar',['Show Sidebar','Hide Sidebar'],'⌘/'],
  ['activity',['Show Activity','Hide Activity'],'⌘.'],
  ['showActivityBySession','Show Activity by Session',''],
  ['showActivityByPriority','Show Activity by Priority',''],
  ['filterSidebar','Focus Tab Filter',''],
  ['colorScheme.auto','Auto Color Scheme',''],
  ['colorScheme.light','Light Color Scheme',''],
  ['colorScheme.dark','Dark Color Scheme',''],
  // Already in the Web Shell: the permanent link (owner pages), and this Web Shell in a new browser tab.
  ['copyWebShellURL','Copy Web Shell URL',''],
  ['copyWebShellTabLink','Copy Web Shell Link to Current Tab',''],
  ['openWebShellInBrowser','Open Web Shell in Browser',''],
  ['changeShortcut','Change Shortcut…','',null,1],
  // Web only (inventory 13.3): the terminal's grid follows the desktop or fits the browser.
  ['gridMode',['Fit Terminal to Browser','Follow Desktop Terminal Size'],'']
];

// ── The look and behaviour rows' settings (phase 7): each key and the app's default for it. The
// server keeps the same table (web_shell.rs, look_pref_default); a state that differs from it makes
// the page load this file at once. The Mac app sends its own values (webShellLookPreferences). ──
var LOOK_DEFAULTS={"interfaceStyle":"classic","tint":true,"selectionFg":"theme","selectionBg":"theme","copyOnSelect":false,"ligatures":true,"boldItalic":"always","forceCursor":false,"optionKey":"automatic","autobalance":true,"focusFollowsMouse":false,"activeBorder":false,"activeBorderColor":"accent","activeBorderHex":"#4C8BF5","activeBorderOpacity":0.85,"activeBorderAnimation":"fade","textContrast":true,"tabIconCount":3,"tabIconColor":"always","sidebarTextSize":0,"inactiveFade":"surfaceAndContent","fadeInactiveWindows":true,"smoothScrolling":false,"preferGeneratedTitles":true,"includeIdleProcesses":true,"showProcessesInActivity":true,"terminalNotifications":true,"tabButton.activity":true,"tabButton.commandPalette":true,"tabButton.newTab":true,"paneButton.splitRight":true,"paneButton.splitDown":true,"paneButton.floatPane":true,"paneButton.zoomPane":true,"paneButton.minimizeFloating":true,"paneButton.closePane":true};
// Toggle rows: pin -> key.
var LOOK_TOGGLES={toggleTintWithTheme:'tint',toggleLigatures:'ligatures',toggleForceCursor:'forceCursor',autobalanceSplits:'autobalance',
  toggleFocusFollowsMouse:'focusFollowsMouse',toggleActiveBorder:'activeBorder',toggleTextContrast:'textContrast',
  toggleFadeInactiveWindows:'fadeInactiveWindows',toggleSmoothScrolling:'smoothScrolling',toggleGeneratedTitles:'preferGeneratedTitles',
  toggleIdleProcesses:'includeIdleProcesses',toggleProcessesInTabs:'showProcessesInActivity',toggleTerminalNotifications:'terminalNotifications'};
// Choice pages: id -> [key, [[value, label]…]] (PaletteChoices.swift's options and labels).
var SELECTION_OPTIONS=[['theme','Theme'],['cellForeground','Cell Foreground'],['cellBackground','Cell Background']];
var LOOK_CHOICES={
  selectionForeground:['selectionFg',SELECTION_OPTIONS],
  selectionBackground:['selectionBg',SELECTION_OPTIONS],
  copyOnSelection:['copyOnSelect',[[false,'Off'],[true,'On']]],
  boldItalic:['boldItalic',[['always','Always'],['ifFontHasThem','If the font has them'],['boldOnly','Bold only'],['italicOnly','Italic only'],['neither','Neither']]],
  tabIconColor:['tabIconColor',[['always','Always'],['activePanes','For active panes'],['activeTabs','For active tabs'],['never','Never']]],
  sidebarTextSize:['sidebarTextSize',[[0,'System'],[13,'13 pt'],[14,'14 pt'],[15,'15 pt']]],
  inactiveFade:['inactiveFade',[['none','Off'],['surface','Surface'],['content','Content'],['surfaceAndContent','Surface & Content']]]
};
// Change Interface Style and Change Option Key Behavior: the app's subpages.
var INTERFACE_STYLES=[['classic','Classic'],['glass','Glass']];
var OPTION_KEYS=[['automatic','Automatic (by keyboard layout)'],['composesCharacters','Composes characters'],['sendsAlt','Sends Alt'],
  ['leftSendsAlt','Left sends Alt'],['rightSendsAlt','Right sends Alt']];
// The placeholder each look page shows (Workspace.swift's PaletteSubpage, PaletteChoice.placeholder).
var LOOK_PH={selectionForeground:'Select Selection Foreground…',selectionBackground:'Select Selection Background…',copyOnSelection:'Set copy on selection…',
  boldItalic:'Select Bold and Italic…',tabIconCount:'Select Tab Icon Count…',tabIconColor:'Select Tab Icon Color…',sidebarTextSize:'Select Sidebar Text Size…',
  inactiveFade:'Select Fade Inactive Panes…'};
function lookPref(prefs,key){var v=prefs?prefs[key]:undefined;return v===undefined||v===null?LOOK_DEFAULTS[key]:v;}

// ── Value pages (PaletteChoices.swift ValueEntry): ranges, hints and invalid texts ──
var VALUE_IDS=['fontSize','characterSpacing','lineHeight','horizontalPadding','verticalPadding','blinkInterval'];
var CHIPS={terminalFont:'Terminal Font',fontSize:'Terminal Font Size',blinkInterval:'Cursor Blink Interval',language:'Language',
  animationStyle:'Animation Style',lightTheme:'Theme',darkTheme:'Theme',characterSpacing:'Character Spacing',lineHeight:'Line Height',
  horizontalPadding:'Horizontal Padding',verticalPadding:'Vertical Padding',selectionForeground:'Selection Foreground',
  selectionBackground:'Selection Background',copyOnSelection:'Copy on selection',boldItalic:'Bold and Italic',tabIconCount:'Tab Icon Count',
  tabIconColor:'Tab Icon Color',sidebarTextSize:'Sidebar Text Size',inactiveFade:'Fade Inactive Panes'};
var VALUE_TEXT={
  fontSize:['8 pt–64 pt','Type a terminal font size','Enter a size from 8 pt to 64 pt'],
  characterSpacing:['-5–20 px or -50–100%','Type a spacing in pixels, or a percentage such as 10%','Enter a spacing from -5 px to 20 px, or -50% to 100%'],
  lineHeight:['-25%–100%','Type a line height adjustment in percent','Enter a line height from -25% to 100%'],
  blinkInterval:['Preset or 0–2000 ms…','No matching options','Choose a preset or enter a whole number from 0 to 2000 ms'],
  horizontalPadding:['0–48 pt','Type a padding in points','Enter a padding from 0 pt to 48 pt'],
  verticalPadding:['0–48 pt','Type a padding in points','Enter a padding from 0 pt to 48 pt']
};
// "14", "14 pt", "2 px", "25%", "300 ms" -> {unit, n}, or null when out of range or not a number.
function parseValue(id,text){
  var body=String(text).trim().toLowerCase(),suffix='';
  var units=['pt','px','ms','%'];
  for(var i=0;i<units.length;i++){if(body.slice(-units[i].length)===units[i]){suffix=units[i];body=body.slice(0,-units[i].length).trim();break;}}
  if(!body||!/^[0-9.\-]+$/.test(body))return null;
  var n=Number(body);if(!isFinite(n)||isNaN(n))return null;
  function within(a,b){return n>=a&&n<=b;}
  switch(id){
    case 'fontSize':return (suffix===''||suffix==='pt')&&within(8,64)?{u:'pt',n:n}:null;
    case 'characterSpacing':
      if(suffix==='%')return within(-50,100)?{u:'%',n:n}:null;
      return (suffix===''||suffix==='px')&&within(-5,20)?{u:'px',n:n}:null;
    case 'lineHeight':return (suffix===''||suffix==='%')&&within(-25,100)?{u:'%',n:n}:null;
    case 'blinkInterval':return (suffix===''||suffix==='ms')&&n===Math.round(n)&&within(0,2000)?{u:'ms',n:n}:null;
    default:return (suffix===''||suffix==='pt')&&within(0,48)?{u:'pt',n:n}:null;
  }
}
function num(n){return n===Math.round(n)?String(n):String(+n.toPrecision(6));}
function formatValue(v){return num(v.n)+(v.u==='%'?'%':' '+v.u);}

core.search={tokens:tokens,score:score,ranked:ranked,highlights:highlights};
core.keywords=KW;core.extraKeywords=EXTRA_KW;core.keywordsFor=keywordsFor;core.localizedKeywords=localizedKeywords;
core.root=ROOT;core.zhTable=ZH;core.T=T;core.parseValue=parseValue;core.formatValue=formatValue;core.valueText=VALUE_TEXT;
core.webZh=WEB_ZH;core.lookDefaults=LOOK_DEFAULTS;core.lookToggles=LOOK_TOGGLES;core.lookChoices=LOOK_CHOICES;core.lookPref=lookPref;
G.FuguePaletteCore=core;
if(typeof document==='undefined'||!G._wbPrefs)return;
var PR=G._wbPrefs;
core.zh=/^zh/i.test(document.documentElement.lang||'');
function el(tag,cls,text){var e=document.createElement(tag);if(cls)e.className=cls;if(text!=null)e.textContent=text;return e;}
function cap(s){return s.charAt(0).toUpperCase()+s.slice(1);}

// ── The phone's settings panel (mobile plan §3): a sheet from ⋯ › Settings (the desktop layout's ⚙).
// Every row stays in this browser: "This phone" rows as device settings (fugue.wt.device.*), the
// rest as this browser's own preferences for the layout on screen (index.html's _wbPrefs), which the
// desktop palette changes too. ──
var SS_CSS=[
'#set-sheet{position:fixed;inset:0;z-index:420;pointer-events:none;font:15px/1.25 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:var(--wt-fg)}',
'#set-sheet .ss-dim{position:absolute;inset:0;background:rgba(0,0,0,.35);opacity:0;transition:opacity .25s ease}',
'#set-sheet .ss-panel{position:absolute;left:0;right:0;bottom:0;top:calc(44px + env(safe-area-inset-top,0px));display:flex;flex-direction:column;overflow:hidden;',
'  background:var(--wt-win);border-radius:14px 14px 0 0;box-shadow:0 -6px 30px rgba(0,0,0,.25);transform:translateY(100%);transition:transform .3s cubic-bezier(.2,.8,.2,1)}',
'#set-sheet.open{pointer-events:auto}#set-sheet.open .ss-dim{opacity:1}#set-sheet.open .ss-panel{transform:none}',
'#set-sheet .ss-grip{flex:0 0 auto;width:36px;height:5px;border-radius:3px;background:rgba(var(--wt-fg-rgb),.22);margin:7px auto 0}',
'#set-sheet .ss-head{flex:0 0 44px;display:flex;align-items:center;gap:8px;padding:0 16px}',
'#set-sheet .ss-title{flex:1;font:700 20px/1 -apple-system,BlinkMacSystemFont,sans-serif;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#set-sheet .ss-head button{border:0;background:none;color:var(--wt-accent);font:500 16px/1 -apple-system,BlinkMacSystemFont,sans-serif;padding:8px 0;cursor:pointer}',
'#set-sheet .ss-back{display:none}#set-sheet.nested .ss-back{display:inline-flex;align-items:center;gap:2px}#set-sheet.nested .ss-title{font-size:17px;text-align:center}',
'#set-sheet .ss-back svg{width:11px;height:18px}#set-sheet .ss-back svg *{fill:none;stroke:currentColor;stroke-width:2.2;stroke-linecap:round;stroke-linejoin:round}',
'#set-sheet .ss-pages{position:relative;flex:1;overflow:hidden}',
'#set-sheet .ss-page{position:absolute;inset:0;overflow-y:auto;-webkit-overflow-scrolling:touch;overscroll-behavior:contain;padding:0 16px calc(28px + env(safe-area-inset-bottom,0px));',
'  transition:transform .28s cubic-bezier(.2,.8,.2,1),opacity .28s ease;background:var(--wt-win)}',
'#set-sheet .ss-page.off-r{transform:translateX(100%)}#set-sheet .ss-page.off-l{transform:translateX(-30%);opacity:0}',
'#set-sheet .ss-sec{display:flex;align-items:center;justify-content:space-between;margin:18px 4px 6px;font:600 12px/1 -apple-system,sans-serif;letter-spacing:.04em;text-transform:uppercase;color:var(--wt-sec)}',
'#set-sheet .ss-note{margin:6px 4px 0;font-size:12px;color:var(--wt-ter)}#set-sheet .ss-scope{margin:2px 4px 4px}',
'#set-sheet .ss-group{background:var(--wt-raised);border-radius:12px;overflow:hidden}',
'#set-sheet .ss-row{display:flex;align-items:center;gap:10px;min-height:44px;padding:0 12px 0 14px;position:relative;cursor:pointer;-webkit-tap-highlight-color:transparent}',
'#set-sheet .ss-row+.ss-row::before{content:"";position:absolute;top:0;left:14px;right:0;height:.5px;background:rgba(var(--wt-fg-rgb),.12)}',
'#set-sheet .ss-row:active:not(.off){background:rgba(var(--wt-fg-rgb),.06)}',
'#set-sheet .ss-row.off{opacity:.45;cursor:default}',
'#set-sheet .ss-l{flex:1 1 auto;min-width:0}',
'#set-sheet .ss-v{flex:0 1 auto;color:var(--wt-sec);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#set-sheet .ss-chev{flex:0 0 7px;width:7px;height:12px;color:var(--wt-ter)}#set-sheet .ss-chev *{fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}',
'#set-sheet .ss-ck{flex:0 0 14px;width:14px;height:12px;color:var(--wt-accent)}#set-sheet .ss-ck *{fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}',
'#set-sheet .ss-tog{flex:0 0 51px;width:51px;height:31px;border-radius:16px;background:rgba(var(--wt-fg-rgb),.18);position:relative;transition:background .2s ease}',
'#set-sheet .ss-tog::after{content:"";position:absolute;top:2px;left:2px;width:27px;height:27px;border-radius:50%;background:#fff;box-shadow:0 2px 4px rgba(0,0,0,.25);transition:transform .2s ease}',
'#set-sheet .ss-tog.on{background:#34c759}#set-sheet .ss-tog.on::after{transform:translateX(20px)}',
'#set-sheet .ss-steps{flex:0 0 auto;display:inline-flex;border-radius:8px;overflow:hidden;background:rgba(var(--wt-fg-rgb),.08)}',
'#set-sheet .ss-steps button{border:0;background:none;color:var(--wt-fg);font:500 15px/1 -apple-system,sans-serif;width:42px;height:30px;cursor:pointer}',
'#set-sheet .ss-steps button+button{border-left:.5px solid rgba(var(--wt-fg-rgb),.15)}',
'#set-sheet .ss-sw{display:inline-flex;gap:6px}#set-sheet .ss-sw i{width:22px;height:22px;border-radius:5px;box-shadow:inset 0 0 0 1px rgba(var(--wt-fg-rgb),.2)}',
'#set-sheet .ss-reset{color:var(--wt-err)}',
'#set-sheet .ss-color{flex:0 0 44px;width:44px;height:30px;padding:0;border:0;border-radius:7px;background:none}',
'#set-sheet .ss-row.ss-st{opacity:1;cursor:default}#set-sheet .ss-row.ss-st .ss-l{color:var(--wt-sec);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}'
].join('\n');
var SS_SVG={chev:'<svg class="ss-chev" viewBox="0 0 7 12" aria-hidden="true"><path d="M1.5 1.5l4 4.5-4 4.5"/></svg>',
  ck:'<svg class="ss-ck" viewBox="0 0 14 12" aria-hidden="true"><path d="M1.8 6.4l3.4 3.4 7-7.6"/></svg>',
  back:'<svg viewBox="0 0 11 18" aria-hidden="true"><path d="M9 2L2 9l7 7"/></svg>'};
var ss=null;
var SS_MODES=[['terminal','Terminal'],['deck','Agents']];
function ssMode(){return document.body.classList.contains('deck-mode')?'deck':'terminal';}
// Where a row acts (its `when`, words joined by spaces): 'term' only in Terminal mode (Deck mode
// hides the terminals, their tabs and panes, and draws its own view), 'wide' only in the desktop
// layout (index.html's desktop-workspace), 'narrow' only in the phone's. A row is shown only where
// it acts; its value and its effect elsewhere stay. The list follows a change of mode or layout.
function ssWide(){return document.body.classList.contains('desktop-workspace');}
function ssWhereKey(){return ssMode()+(ssWide()?' wide':' narrow');}
function ssApplies(when){
  if(!when)return true;
  var deck=ssMode()==='deck',wide=ssWide();
  return when.split(' ').every(function(w){return w==='term'?!deck:w==='wide'?wide:w==='narrow'?!wide:true;});
}
function ssIn(when,rows){rows.forEach(function(r){if(r&&!r.when)r.when=when;});return rows;}
// The pages under those rows act where their row does.
var SS_SCOPE={termSize:'term',keyBar:'term narrow',returnKey:'term narrow',inputMode:'term narrow',theme:'term',interfaceStyle:'term',
  tabIconColor:'term',sidebarTextSize:'term',paneBehavior:'term',borderColor:'term',borderTransition:'term',padding:'term wide',metrics:'term',
  boldItalic:'term',cursorStyle:'term',blinkSpeed:'term',selectionFg:'term',selectionBg:'term',tabStyle:'term wide',paneStyle:'term wide'};
function ssDevice(k,v){return arguments.length>1?PR.device(k,v):PR.device(k);}
// Shared rows (the preferences): every page may change its own (they stay in its browser).
function ssShared(){return PR.canWrite();}
function ssTermSize(){var ps=G._wbPrimarySession;return ps&&ps.fixedSize?'follow':'owner';}
function ssCurrentFont(){var ps=G._wbPrimarySession;return ps&&ps.term?+ps.term.options.fontSize:13;}
function ssRefitPrimary(){var ps=G._wbPrimarySession;if(ps&&ps.applyAutoFontSize){try{ps.applyAutoFontSize();ps.refitNow();}catch(_e){}}}
function ssThemeTile(id){var t=PR.themes().filter(function(x){return x.id===id;})[0];var i=el('i');if(t)i.style.background='linear-gradient(135deg,'+t.c[0]+' 50%,'+t.c[13]+' 50%)';return i;}
// One row: {l (label), v (value text), sub (page), tog (bool getter), set, steps:[dec,inc], shared, ck, run, cls}
function ssRow(r){
  var row=el('div','ss-row'+(r.cls?' '+r.cls:'')),off=r.shared&&!ssShared();
  if(off)row.classList.add('off');
  row.appendChild(el('span','ss-l',T(r.l)));
  if(r.sw)row.appendChild(r.sw);
  if(r.v!=null)row.appendChild(el('span','ss-v',r.v));
  if(r.steps){
    var g=el('span','ss-steps');
    r.steps.forEach(function(st){var b=el('button',null,st[0]);b.type='button';b.addEventListener('click',function(e){e.stopPropagation();if(!off){st[1]();ssRender();}});g.appendChild(b);});
    row.appendChild(g);
  }
  if(r.tog){var t=el('span','ss-tog'+(r.tog()?' on':''));t.setAttribute('role','switch');t.setAttribute('aria-checked',r.tog()?'true':'false');row.appendChild(t);}
  if(r.ck)row.insertAdjacentHTML('beforeend',SS_SVG.ck);
  if(r.sub)row.insertAdjacentHTML('beforeend',SS_SVG.chev);
  row.addEventListener('click',function(){
    if(off)return;
    if(r.sub){if(r.pre)r.pre();ssPush(r.sub);return;}
    if(r.tog){r.set(!r.tog());ssRender();return;}
    if(r.run){r.run();ssRender();}
  });
  return row;
}
function ssSection(page,title,_badge,rows,note){
  rows=rows.filter(function(r){return r&&ssApplies(r.when);});
  if(!rows.length)return;
  var h=el('div','ss-sec');h.appendChild(el('span',null,T(title)));
  page.appendChild(h);
  var g=el('div','ss-group');rows.forEach(function(r){g.appendChild(ssRow(r));});page.appendChild(g);
  if(note)page.appendChild(el('div','ss-note',T(note)));
}
function ssChoice(title,options,get,set,shared){
  return {title:title,build:function(page){
    ssSection(page,'',null,options.map(function(o){return {l:o[1],ck:get()===o[0],shared:shared,run:function(){set(o[0]);}};}));
  }};
}
function ssStepper(label,get,set,step,min,max,fmt){
  return {l:label,v:fmt(get()),steps:[['−',function(){set(Math.max(min,Math.round((get()-step)*10)/10));}],['+',function(){set(Math.min(max,Math.round((get()+step)*10)/10));}]],shared:true};
}
function label(options,v){var o=options.filter(function(x){return x[0]===v;})[0];return o?T(o[1]):'';}
// Remote Hosts: the hosts with their state (the tree) and addresses (nav remoteHosts, loaded on open);
// the host page while it is shown follows the tree (a host connects and disconnects on its own).
var ssHostId=null,ssHostTimer=0;
// The server's list (nav remoteHosts: every saved host, with its state) over the tree's.
function ssHosts(){
  if(!hostList)return hostsNow();
  var byId={};treeHosts().forEach(function(h){byId[h.id]=h;});
  return hostList.map(function(h){return Object.assign({},byId[h.id]||{},h);});
}
function ssHostNow(){return ssHosts().filter(function(h){return h.id===ssHostId;})[0]||null;}
// Redrawn when a host is added, removed, renamed, connects or drops (not on each reconnect attempt).
function ssHostKey(){return JSON.stringify(ssHosts().map(function(h){return [h.id,h.name,h.address,h.state==='connected'||h.state==='connecting'?h.state:''];}));}
function ssHostsSection(page){
  var hosts=ssHosts(),shown=ssHostKey();
  clearInterval(ssHostTimer);
  ssHostTimer=setInterval(function(){
    if(!ss||!ss.root.classList.contains('open')){clearInterval(ssHostTimer);return;}
    loadHosts().then(function(){if(ss&&ss.root.classList.contains('open')&&ssHostKey()!==shown){shown=ssHostKey();ssRender();}});
  },2000);
  if(hostList===null)loadHosts().then(function(){if(ss&&ss.root.classList.contains('open')&&ssHostKey()!==shown){shown=ssHostKey();ssRender();}});
  ssSection(page,'Remote Hosts',null,hosts.map(function(h){
    return {l:h.name,v:hostStatus(h),sub:'host',pre:function(){ssHostId=h.id;}};
  }).concat([{l:'Add Remote Host…',run:function(){ssClose();hostDialog(null);}}]),hosts.length?null:'No remote hosts configured');
}
var SS_SCHEMES=[['auto','Auto'],['light','Light'],['dark','Dark']],SS_SIZES=[['owner','Fit phone'],['follow','Follow Mac']],SS_BARS=[['standard','Standard'],['agent','Agent']],
  SS_RETURN=[['run','Send & run'],['insert','Insert only'],['newline','Newline']],SS_INPUT=[['compose','Compose'],['direct','Direct']],
  SS_LANG=[['system','System'],['en','English'],['zh-Hans','简体中文']],SS_TABS=[['above','Above'],['left','Left Side'],['right','Right Side']],
  SS_PANES=[['comfortable','Comfortable'],['compact','Compact']],SS_CURSORS=[['block','Block'],['bar','Bar'],['underline','Underline']],
  SS_BLINKS=[['off','Off'],['slow','Slow'],['normal','Normal'],['fast','Fast'],['custom','Custom']];
// Pane Behavior's highlight colours and transitions (ActivePaneHighlightColor / Animation).
var BORDER_COLORS=[['accent','Accent'],['cursor','Cursor'],['foreground','Foreground'],['custom','Custom']],
  BORDER_TRANSITIONS=[['fade','Fade'],['move','Move'],['off','Off']];
// FontStyleSynthesis.detail: the footer under Bold and italic.
var BOLD_ITALIC_DETAIL={always:'Always draws bold or slanted text, even when the font doesn\'t include those styles.',
  ifFontHasThem:'Uses only the font\'s own bold and italic. A font without them draws plain text.',
  boldOnly:'Italic text draws upright. Bold uses the font\'s bold, faked if it has none.',
  italicOnly:'Bold text draws at the regular weight. Italic uses the font\'s italic, faked if it has none.',
  neither:'Bold and italic text draw like regular text.'};
// The app's Show tab icons slider: up to three in a sidebar, five above.
function ssIconLimit(){return /^(left|right)$/.test(PR.get('tabStyle')||'')?3:5;}
function ssBlinkMs(){var n=+PR.get('blinkMs');return n>=1&&n<=2000?n:500;}
// A look setting's switch and choice page (LOOK_DEFAULTS when neither layer has a value).
function ssLookToggle(l,key){return {l:l,tog:function(){return look(key)===true;},set:function(on){var o={};o[key]=on;PR.set(o);},shared:true};}
function ssLookChoice(title,key,options){return ssChoice(title,options,function(){var v=look(key);return typeof options[0][0]==='number'?+v||0:v;},function(v){var o={};o[key]=v;PR.set(o);},true);}
// Send Diagnostics: every record the phone's Agents mode kept of its returns to the list
// (_wbDeckDiag), sent to the server (its web-diag.jsonl); the row says how it went.
var ssDiag='';
function ssSendDiag(){
  var d=G._wbDeckDiag;if(!d||ssDiag==='sending')return;ssDiag='sending';
  d.send().then(function(n){ssDiag=n?'sent:'+n:'none';ssRender();},function(){ssDiag='failed';ssRender();});
}
function ssDiagNote(){
  if(ssDiag==='sending')return T('Sending…');if(ssDiag==='failed')return T('Could not send');if(ssDiag==='none')return T('Nothing recorded yet');
  if(ssDiag.indexOf('sent:')===0)return T('Sent {0}').replace('{0}',ssDiag.slice(5));return '';
}
var SS_PAGES={
  main:{title:'Settings',build:function(page){
    var p=PR.get(),own=+ssDevice('fontSize')||0,touch=document.body.classList.contains('touch');
    // Where these apply: this browser only, the layout on screen (the other layout keeps its own).
    page.appendChild(el('div','ss-note ss-scope',T(ssWide()?'Applies to this browser only, in the desktop layout.':'Applies to this browser only, in the phone layout.')));
    ssSection(page,'This Phone',null,[
      G._wbMode?{l:'Mode',v:label(SS_MODES,ssMode()),sub:'deckMode'}:null,
      {when:'term narrow',l:'Text size',v:own?String(own):T('Auto')+' · '+ssCurrentFont(),steps:[['A−',function(){ssDevice('fontSize',Math.max(8,(own||ssCurrentFont())-.5));ssRefitPrimary();}],
        ['A+',function(){ssDevice('fontSize',Math.min(20,(own||ssCurrentFont())+.5));ssRefitPrimary();}]],run:function(){if(own){ssDevice('fontSize',null);ssRefitPrimary();}}},
      {when:'term',l:'Terminal size',v:label(SS_SIZES,ssTermSize()),sub:'termSize'},
      touch&&document.getElementById('mobile-bar-keys')?{when:'term narrow',l:'Key bar',v:label(SS_BARS,ssDevice('keyBar')||'standard'),sub:'keyBar'}:null,
      touch&&document.body.classList.contains('has-token')?{when:'term narrow',l:'Return key',v:label(SS_RETURN,ssDevice('returnKey')||'run'),sub:'returnKey'}:null,
      touch&&document.body.classList.contains('has-token')?{when:'term narrow',l:'Input mode',v:label(SS_INPUT,ssDevice('inputMode')==='direct'?'direct':'compose'),sub:'inputMode'}:null,
      G._wbSetKbKeepSize?{when:'term narrow',l:'Keep size when keyboard opens',tog:function(){return ssDevice('kbKeepSize')!=='0';},set:function(on){G._wbSetKbKeepSize(on);}}:null,
      navigator.wakeLock?{l:'Keep screen awake',tog:function(){return ssDevice('wakeLock')==='1';},set:function(on){ssDevice('wakeLock',on?'1':null);if(G._wbSyncWakeLock)G._wbSyncWakeLock();}}:null,
      G._wbNotifications&&typeof Notification!=='undefined'?{l:'Notifications',tog:function(){return G._wbNotifications.enabled();},set:function(on){G._wbNotifications.setEnabled(on);setTimeout(ssRender,400);}}:null
    ]);
    var lt=PR.get('lightTheme')||G._wbThemeId(false),dt=PR.get('darkTheme')||G._wbThemeId(true);
    var sw=el('span','ss-sw');sw.appendChild(ssThemeTile(lt));sw.appendChild(ssThemeTile(dt));
    // No theme list (a server the app has not sent its themes to): the page's built-in colours.
    var noThemes=!PR.themes().length;
    var lh=+p.lineHeight||0,cs=+p.charSpacing||0,blink=p.cursorBlink||'normal';
    // The app's Settings window, Interface then Terminal, in its sections, labels and values.
    ssSection(page,'Appearance',null,[
      {l:'Color scheme',v:label(SS_SCHEMES,p.colorScheme||'auto'),sub:'scheme',shared:true}
    ].concat(ssIn('term',[
      {l:'Interface style',v:label(INTERFACE_STYLES,look('interfaceStyle')),sub:'interfaceStyle',shared:true},
      ssLookToggle('Tint with theme','tint'),
      noThemes?{l:'Theme',v:T('Default'),cls:'off'}:{l:'Theme',sw:sw,sub:'theme',shared:true}
    ])),noThemes&&ssApplies('term')?'Themes appear once the Fugue app has connected to this server.':null);
    ssSection(page,'Tabs',null,ssIn('term',[
      ssStepper('Show tab icons',function(){return Math.min(+look('tabIconCount')||0,ssIconLimit());},function(v){PR.set({tabIconCount:v});},1,0,ssIconLimit(),String),
      {l:'Use color for tab icons',v:label(LOOK_CHOICES.tabIconColor[1],look('tabIconColor')),sub:'tabIconColor',shared:true}
    ]));
    ssSection(page,'Window',null,ssIn('term',[{l:'Sidebar text size',v:label(LOOK_CHOICES.sidebarTextSize[1],+look('sidebarTextSize')||0),sub:'sidebarTextSize',shared:true}]));
    ssSection(page,'Panes',null,ssIn('term',[{l:'Customize pane behavior',sub:'paneBehavior',shared:true}]));
    ssSection(page,'Typography',null,ssIn('term',[{l:'Advanced',v:num(lh)+'% · '+num(cs)+(p.charSpacingUnit==='%'?'%':' px'),sub:'metrics',shared:true}]));
    ssSection(page,'Colors',null,ssIn('term',[ssLookToggle('Improve text contrast','textContrast')]),'Adjust unreadable text against its background.');
    ssSection(page,'Cursor',null,ssIn('term',[
      {l:'Cursor style',v:label(SS_CURSORS,p.cursorStyle||'block'),sub:'cursorStyle',shared:true},
      {l:'Blink speed',v:label(SS_BLINKS,blink),sub:'blinkSpeed',shared:true},
      blink==='custom'?ssStepper('Blink interval',ssBlinkMs,function(v){PR.set({blinkMs:v});},50,1,2000,function(v){return num(v)+' ms';}):null,
      ssLookToggle('Force style','forceCursor')
    ]),'Ignore application requests to change cursor shape.');
    // The phone selects the terminal's text in its Text sheet (a long press): copy on selection
    // and the selection colours apply there, and in the terminal.
    ssSection(page,'Selection',null,ssIn('term',[
      ssLookToggle('Copy on selection','copyOnSelect'),
      {l:'Foreground',v:label(SELECTION_OPTIONS,look('selectionFg')),sub:'selectionFg',shared:true},
      {l:'Background',v:label(SELECTION_OPTIONS,look('selectionBg')),sub:'selectionBg',shared:true}
    ]));
    ssSection(page,'Titles',null,ssIn('term',[ssLookToggle('Prefer generated titles','preferGeneratedTitles')]),
      'Show the running program and its directory instead of titles that shells set. Titles that programs set for themselves, and names you give tabs, still appear.');
    ssSection(page,'Behaviour',null,[
      {l:'Language',v:label(SS_LANG,p.language||'system'),sub:'language',shared:true},
      {when:'term',l:'Confirm multi-line paste',tog:function(){return PR.get('confirmPaste')!==false;},set:function(on){PR.set({confirmPaste:on});},shared:true},
      {when:'term',l:'Show activity in tabs',tog:function(){return PR.get('activityInTabs')!==false;},set:function(on){PR.set({activityInTabs:on});},shared:true}
    ]);
    if(G._wbPal&&PR.owner())ssHostsSection(page);
    ssSection(page,'Larger Screens',null,ssIn('term wide',[
      {l:'Tab style',v:label(SS_TABS,p.tabStyle||'above'),sub:'tabStyle',shared:true},
      {l:'Pane style',v:label(SS_PANES,p.paneStyle||'comfortable'),sub:'paneStyle',shared:true},
      {l:'Pane headers',tog:function(){return PR.get('paneHeaders')!==false;},set:function(on){PR.set({paneHeaders:on});},shared:true},
      ssStepper('Terminal font size',function(){return +PR.get('fontSize')||12;},function(v){PR.set({fontSize:v});},1,8,64,function(v){return num(v)+' pt';})
    ]));
    // Reset: this layout's own settings (the other layout's stay); on the phone the device rows too.
    var resetLabel=ssWide()?"Reset this browser's settings":"Reset this phone's settings";
    ssSection(page,'About',null,[G._wbDeckDiag?{when:'narrow',l:'Send Diagnostics',v:ssDiagNote(),run:ssSendDiag}:null,{l:resetLabel,cls:'ss-reset',run:function(){
      if(!window.confirm(T(resetLabel)+'?'))return;
      var wide=ssWide();PR.reset(wide?'desktop':'phone');
      if(!wide)try{Object.keys(localStorage).forEach(function(k){if(k.indexOf('fugue.wt.device.')===0||k==='fugue.wt.gridMode')localStorage.removeItem(k);});}catch(_e){}
      location.reload();}}]);
  }},
  // Terminal or Agents mode (internally 'deck'; index.html's _wbMode, kept by this browser), as the
  // tabs sheet's switch.
  deckMode:ssChoice('Mode',SS_MODES,ssMode,function(v){G._wbMode(v);}),
  termSize:ssChoice('Terminal size',SS_SIZES,ssTermSize,function(v){
    if(v===ssTermSize())return;
    if(G._wbGridModeClick)G._wbGridModeClick();else{var b=document.getElementById('grid-mode-btn');if(b)b.click();}
    if(G._wbSetGlobalGridMode)G._wbSetGlobalGridMode(v);}),
  keyBar:ssChoice('Key bar',SS_BARS,function(){return ssDevice('keyBar')||'standard';},function(v){ssDevice('keyBar',v==='standard'?null:v);if(G._wbApplyKeyBar)G._wbApplyKeyBar(v);}),
  returnKey:ssChoice('Return key',SS_RETURN,function(){return ssDevice('returnKey')||'run';},function(v){ssDevice('returnKey',v==='run'?null:v);}),
  inputMode:ssChoice('Input mode',SS_INPUT,function(){return ssDevice('inputMode')==='direct'?'direct':'compose';},function(v){if(G._wbSetInputMode)G._wbSetInputMode(v);else ssDevice('inputMode',v);}),
  scheme:ssChoice('Color scheme',SS_SCHEMES,function(){return PR.get('colorScheme')||'auto';},function(v){PR.set({colorScheme:v});},true),
  language:ssChoice('Language',SS_LANG,function(){return PR.get('language')||'system';},function(v){PR.set({language:v});},true),
  tabStyle:ssChoice('Tab style',SS_TABS,function(){return PR.get('tabStyle')||'above';},function(v){PR.set({tabStyle:v});},true),
  paneStyle:ssChoice('Pane style',SS_PANES,function(){return PR.get('paneStyle')||'comfortable';},function(v){PR.set({paneStyle:v});},true),
  host:{title:function(){var h=ssHostNow();return h?h.name:T('Remote Host');},build:function(page){
    var h=ssHostNow();if(!h){ssSection(page,'',null,[{l:'No remote hosts configured',cls:'off'}]);return;}
    var online=h.state==='connected';
    ssSection(page,'',null,[{l:hostStatus(h),v:hostBadge(h),cls:'off ss-st'},h.address?{l:h.address,cls:'off ss-st'}:null]);
    function done(){P.refresh().then(ssRender);loadHosts().then(ssRender);}
    function run(body){P.api('POST',body).then(function(j){if(body.action==='newSession'){ssClose();openAnswer(j);}else done();}).catch(function(e){P.fail(e);done();});}
    ssSection(page,'',null,(online?[{l:'New Session',run:function(){run({action:'newSession',host:h.id});}},{l:'Disconnect Host',run:function(){run({action:'disconnectHost',id:h.id});}}]
      :[{l:'Reconnect',run:function(){run({action:'reconnectHost',id:h.id});}}]).concat([{l:'Edit Host…',run:function(){hostDialog(h);}}]));
    ssSection(page,'',null,[{l:'Remove Host',cls:'ss-reset',run:function(){
      if(!window.confirm(T('Remove Host')+' “'+h.name+'”?'))return;
      P.api('POST',{action:'removeRemoteHost',id:h.id}).then(function(){loadHosts();return P.refresh();}).then(function(){if(ss.stack.length>1)ssPop();ssRender();}).catch(P.fail);}}]);
  }},
  theme:{title:'Theme',build:function(page){
    var dark=PR.isDark(),cur=G._wbThemeId(dark);
    ssSection(page,'',null,[{l:'Follow Mac',shared:true,tog:function(){return !PR.isWeb('lightTheme')&&!PR.isWeb('darkTheme');},
      set:function(on){if(on)PR.set({lightTheme:null,darkTheme:null});else{var o={};o[dark?'darkTheme':'lightTheme']=cur;PR.set(o);}}}]);
    ssSection(page,dark?'Dark':'Light',null,themesFor(dark).map(function(t){var o={};o[dark?'darkTheme':'lightTheme']=t.id;
      return {l:t.n,sw:ssThemeTile(t.id),ck:t.id===cur,shared:true,run:function(){PR.set(o);}};}));
  }},
  interfaceStyle:ssLookChoice('Interface style','interfaceStyle',INTERFACE_STYLES),
  tabIconColor:ssLookChoice('Use color for tab icons','tabIconColor',LOOK_CHOICES.tabIconColor[1]),
  sidebarTextSize:ssLookChoice('Sidebar text size','sidebarTextSize',LOOK_CHOICES.sidebarTextSize[1]),
  cursorStyle:ssChoice('Cursor style',SS_CURSORS,function(){return PR.get('cursorStyle')||'block';},function(v){PR.set({cursorStyle:v});},true),
  // Custom keeps the interval the app or a page set (500 ms, the app's default, otherwise).
  blinkSpeed:ssChoice('Blink speed',SS_BLINKS,function(){return PR.get('cursorBlink')||'normal';},function(v){
    PR.set(v==='custom'&&!(+PR.get('blinkMs')>0)?{cursorBlink:v,blinkMs:500}:{cursorBlink:v});},true),
  selectionFg:ssLookChoice('Foreground','selectionFg',SELECTION_OPTIONS),
  selectionBg:ssLookChoice('Background','selectionBg',SELECTION_OPTIONS),
  boldItalic:{title:'Bold and italic',build:function(page){
    var opts=LOOK_CHOICES.boldItalic[1];
    ssSection(page,'',null,opts.map(function(o){return {l:o[1],ck:look('boldItalic')===o[0],shared:true,run:function(){PR.set({boldItalic:o[0]});}};}),BOLD_ITALIC_DETAIL[look('boldItalic')]);
  }},
  // The app's Advanced Font Settings (Typography › Advanced): its ranges, -50 % to 200 % line height.
  metrics:{title:'Advanced',build:function(page){
    ssSection(page,'',null,[
      ssStepper('Character spacing',function(){return PR.get('charSpacingUnit')==='%'?0:(+PR.get('charSpacing')||0);},function(v){PR.set({charSpacing:v,charSpacingUnit:'px'});},.5,-5,20,function(v){return num(v)+' px';}),
      ssStepper('Line height',function(){return +PR.get('lineHeight')||0;},function(v){PR.set({lineHeight:v});},5,-50,200,function(v){return num(v)+'%';}),
      ssLookToggle('Ligatures','ligatures'),
      {l:'Bold and italic',v:label(LOOK_CHOICES.boldItalic[1],look('boldItalic')),sub:'boldItalic',shared:true}
    ],BOLD_ITALIC_DETAIL[look('boldItalic')]);
  }},
  // The app's Pane Behavior page. Left out on a phone, which shows one pane, the active one, at a
  // time and has no pointer or window focus: Fade inactive panes, Fade panes for inactive windows,
  // Focus follows mouse; and Padding, which only the desktop layout's panes have.
  paneBehavior:{title:'Pane Behavior',build:function(page){
    var p=PR.get(),on=look('activeBorder')===true,col=look('activeBorderColor');
    ssSection(page,'',null,[{when:'wide',l:'Padding',v:num(+p.paddingX||0)+' × '+num(+p.paddingY||0),sub:'padding',shared:true}]);
    var colour=null;
    if(on&&col==='custom'){
      colour=el('input','ss-color');colour.type='color';colour.value=(PR.get('activeBorderHex')||LOOK_DEFAULTS.activeBorderHex).toLowerCase();
      colour.disabled=!ssShared();
      colour.addEventListener('click',function(e){e.stopPropagation();});
      colour.addEventListener('change',function(){PR.set({activeBorderHex:colour.value.toUpperCase()});});
    }
    ssSection(page,'Active Pane',null,[
      ssLookToggle('Highlight active pane edges','activeBorder'),
      on?{l:'Color',v:label(BORDER_COLORS,col),sub:'borderColor',shared:true}:null,
      colour?{l:'Custom color',sw:colour,shared:true}:null,
      on?{l:'Transition',v:label(BORDER_TRANSITIONS,look('activeBorderAnimation')),sub:'borderTransition',shared:true}:null
    ]);
    ssSection(page,'Splits & Focus',null,[ssLookToggle('Autobalance splits','autobalance')]);
  }},
  borderColor:ssLookChoice('Color','activeBorderColor',BORDER_COLORS),
  borderTransition:ssLookChoice('Transition','activeBorderAnimation',BORDER_TRANSITIONS),
  padding:{title:'Padding',build:function(page){
    ssSection(page,'',null,[
      ssStepper('Horizontal',function(){return +PR.get('paddingX');},function(v){PR.set({paddingX:v});},1,0,48,function(v){return num(v)+' pt';}),
      ssStepper('Vertical',function(){return +PR.get('paddingY');},function(v){PR.set({paddingY:v});},1,0,48,function(v){return num(v)+' pt';})
    ]);
  }}
};
function ssEnsure(){
  if(ss)return;
  var style=el('style');style.id='ss-style';style.textContent=SS_CSS;document.head.appendChild(style);
  var root=el('div');root.id='set-sheet';root.setAttribute('role','dialog');root.setAttribute('aria-label','Settings');
  var dim=el('div','ss-dim'),panel=el('div','ss-panel'),grip=el('div','ss-grip'),head=el('div','ss-head');
  var back=el('button','ss-back');back.type='button';back.innerHTML=SS_SVG.back;back.appendChild(el('span',null,T('Settings')));
  var title=el('div','ss-title'),done=el('button','ss-done',T('Done'));done.type='button';
  head.appendChild(back);head.appendChild(title);head.appendChild(done);
  var pages=el('div','ss-pages');
  panel.appendChild(grip);panel.appendChild(head);panel.appendChild(pages);root.appendChild(dim);root.appendChild(panel);document.body.appendChild(root);
  ss={root:root,title:title,pages:pages,stack:[],panel:panel};
  dim.addEventListener('click',ssClose);done.addEventListener('click',ssClose);back.addEventListener('click',ssPop);
  // Drag the grip (or the header) down to close.
  var y0=null;
  head.addEventListener('touchstart',function(e){y0=e.touches[0].clientY;},{passive:true});
  grip.addEventListener('touchstart',function(e){y0=e.touches[0].clientY;},{passive:true});
  panel.addEventListener('touchmove',function(e){if(y0==null)return;var d=Math.max(0,e.touches[0].clientY-y0);panel.style.transition='none';panel.style.transform='translateY('+d+'px)';},{passive:true});
  panel.addEventListener('touchend',function(e){if(y0==null)return;var d=(e.changedTouches[0].clientY-y0);y0=null;panel.style.transition='';panel.style.transform='';if(d>90)ssClose();},{passive:true});
  PR.onChange(function(){if(ss&&ss.root.classList.contains('open'))ssRender();});
  // Terminal or Deck mode, or the layout, changed with the panel open: the list follows. A page
  // that no longer acts (a terminal setting's page once Deck mode shows) gives way to the list.
  var where=ssWhereKey();
  if(typeof MutationObserver==='function')new MutationObserver(function(){
    var k=ssWhereKey();if(k===where)return;where=k;
    if(!ss.root.classList.contains('open')||!ss.stack.length)return;
    if(ss.stack.some(function(s){return !ssApplies(SS_SCOPE[s.name]);}))ssShowMain();else ssRender();
  }).observe(document.body,{attributes:true,attributeFilter:['class']});
}
function ssBuild(name){
  var def=SS_PAGES[name],page=el('div','ss-page');page.setAttribute('data-page',name);def.build(page);return page;
}
function ssRender(){
  if(!ss||!ss.stack.length)return;
  // The page keeps its scroll position (a toggle low on the page used to jump it to the top).
  var top=ss.stack[ss.stack.length-1],fresh=ssBuild(top.name),y=top.el.scrollTop;
  ss.pages.replaceChild(fresh,top.el);top.el=fresh;fresh.scrollTop=y;
  ssShowTitle();
}
function ssShowTitle(){var top=ss.stack[ss.stack.length-1],t=SS_PAGES[top.name].title;ss.title.textContent=typeof t==='function'?t():T(t);ss.root.classList.toggle('nested',ss.stack.length>1);}
function ssPush(name){
  var prev=ss.stack[ss.stack.length-1],page=ssBuild(name);
  page.classList.add('off-r');ss.pages.appendChild(page);ss.stack.push({name:name,el:page});
  void page.offsetWidth;page.classList.remove('off-r');if(prev)prev.el.classList.add('off-l');
  ssShowTitle();
}
function ssPop(){
  if(ss.stack.length<2)return;
  var top=ss.stack.pop(),prev=ss.stack[ss.stack.length-1];
  top.el.classList.add('off-r');prev.el.classList.remove('off-l');
  setTimeout(function(){if(top.el.parentNode)top.el.parentNode.removeChild(top.el);},320);
  ssRender();ssShowTitle();
}
function ssShowMain(){
  ss.pages.textContent='';ss.stack=[];
  var page=ssBuild('main');ss.pages.appendChild(page);ss.stack.push({name:'main',el:page});ssShowTitle();
}
function ssOpen(){
  ssEnsure();
  ssShowMain();
  void ss.root.offsetWidth;ss.root.classList.add('open');
  try{if(document.activeElement)document.activeElement.blur();}catch(_e){}
}
function ssClose(){if(ss)ss.root.classList.remove('open');}
// Keep the screen awake (fugue.wt.device.wakeLock) while the page is shown; the page loads this
// file at start when the setting is on.
(function(){
  var lock=null;
  function want(){return PR.device('wakeLock')==='1'&&document.visibilityState==='visible'&&!!navigator.wakeLock;}
  G._wbSyncWakeLock=function(){
    if(want()&&!lock){navigator.wakeLock.request('screen').then(function(l){lock=l;l.addEventListener('release',function(){lock=null;});},function(){});}
    else if(!want()&&lock){try{lock.release();}catch(_e){}lock=null;}
  };
  document.addEventListener('visibilitychange',G._wbSyncWakeLock);
  G._wbSyncWakeLock();
})();
// The phone's key bar (fugue.wt.device.keyBar): Standard, or Agent (Esc ⇧Tab ↑ ↓ ⏎ ^C Ctrl ⋯) for
// agents' prompts. The keys keep their handlers; they only move between the row and the ⋯ panel.
(function(){
  var KEYBARS={standard:['esc','ctrl','tab','up','down','left','right'],agent:['esc','stab','up','down','enter','ctrlc','ctrl']};
  var rowEl=document.getElementById('mobile-bar-keys'),extraEl=document.getElementById('mobile-extra'),moreBtn=document.getElementById('mobile-more');
  if(!rowEl||!extraEl||!moreBtn)return;
  function keyOf(b){return b.getAttribute('data-sk')||b.getAttribute('data-mod');}
  G._wbApplyKeyBar=function(name){
    var want=KEYBARS[name]||KEYBARS.standard,all=Array.prototype.slice.call(rowEl.children).concat(Array.prototype.slice.call(extraEl.children));
    all.forEach(function(b){if(b!==moreBtn&&want.indexOf(keyOf(b))<0&&b.parentNode===rowEl)extraEl.insertBefore(b,extraEl.firstChild);});
    want.forEach(function(k){var b=all.filter(function(x){return keyOf(x)===k;})[0];if(b)rowEl.insertBefore(b,moreBtn);});
  };
  var saved=PR.device('keyBar');if(saved&&saved!=='standard')G._wbApplyKeyBar(saved);
})();
// Phase 1 kept some settings in this browser's localStorage under keys of their own: they become
// this browser's own settings once (for the layout on screen; a value it already has, or one an
// older page kept on the server, wins), then leave localStorage.
(function(){
  var ls=function(k){try{return localStorage.getItem(k);}catch(_e){return null;}};
  if(ls('fugue.wt.prefsMigrated'))return;
  var keys=['fugue.wt.tabStyle','fugue.wt.fontSize','fugue.wt.cursorBlink','fugue.wt.animation','fugue.wt.confirmPaste','fugue.wt.theme'],old={};
  var ts=ls(keys[0]);if(ts==='above'||ts==='left'||ts==='right')old.tabStyle=ts;
  var fs=parseInt(ls(keys[1]),10);if(fs>=8&&fs<=64)old.fontSize=fs;
  if(ls(keys[2])==='0')old.cursorBlink='off';
  var an=ls(keys[3]);if(an==='snappy'||an==='natural'||an==='off')old.animation=an;
  if(ls(keys[4])==='0')old.confirmPaste=false;
  var th=ls(keys[5]),theme=th&&th!=='desktop'?PR.themes().filter(function(x){return x.id===th;})[0]:null;
  if(theme){old.colorScheme=theme.a==='l'?'light':'dark';old[theme.a==='l'?'lightTheme':'darkTheme']=th;}
  Object.keys(old).forEach(function(k){if(PR.isWeb(k)||PR.get(k)===old[k])delete old[k];});
  function done(){try{keys.forEach(function(k){localStorage.removeItem(k);});localStorage.setItem('fugue.wt.prefsMigrated','1');}catch(_e){}}
  if(Object.keys(old).length)PR.set(old);
  done();
})();
G._wbSettingsPanel={open:ssOpen,close:ssClose,isOpen:function(){return !!ss&&ss.root.classList.contains('open');},
  page:function(){return ss&&ss.stack.length?ss.stack[ss.stack.length-1].name:null;},push:function(n){if(ss)ssPush(n);}};
// ── Look and behaviour (phase 7), terminals: what the look rows change in every terminal, on the
// phone too. xterm.js options where it has them (text contrast, bold, smooth scrolling, Option as
// Meta), parser hooks where it does not (italic, Force Cursor Style), a character joiner for
// ligatures, its blink timer at the app's rates, line heights below 100 %, the selection colours
// and Glass in its theme, and copy on selection. Each session is met when it opens, when the page
// re-applies its preferences, and once here for those already open. ──
var LK={sessions:[],blinkProtos:[]};
function look(k){return lookPref(PR.get(),k);}
// TerminalColorContrast: 4.5:1, the WCAG AA ratio the app's renderer keeps text at.
var CONTRAST_RATIO=4.5,SMOOTH_SCROLL_MS=125;
// Programming ligatures the common coding fonts draw (Fira Code, JetBrains Mono, Cascadia Code…):
// each run is drawn as one string, so the font's own `liga`/`calt` shapes it. A font without
// them draws the same characters. xterm.js has no access to the font's tables, so a ligature
// outside this list stays as separate glyphs.
var LIGATURE_RE=/<!--|<=>|<==|==>|<->|-->|<--|=>>|<<=|>>=|>>>|<<<|===|!==|=\/=|\.\.\.|::=|\|\|=|\|>|<\||&&|\|\||->|<-|=>|<=|>=|==|!=|::|\+\+|--|\*\*|\/\/|\/\*|\*\/|<\/|\/>|<>|\?\?|\?\.|\.\.|:=|#\{|#\[|<<|>>|www/g;
function ligatureRanges(text){var out=[],m;LIGATURE_RE.lastIndex=0;while((m=LIGATURE_RE.exec(text)))out.push([m.index,m.index+m[0].length]);return out;}
// The app's blink rates (TerminalBlinkSpeed): Fast 250, Normal 500, Slow 750 ms, or the custom
// interval; xterm.js blinks every 600 ms.
function blinkMs(){var b=PR.get('cursorBlink');if(b==='fast')return 250;if(b==='slow')return 750;if(b==='custom'){var n=+PR.get('blinkMs');return n>=1&&n<=2000?n:500;}return 500;}
// xterm's CursorBlinkStateManager with the interval the preferences choose (its own logic, the
// constant replaced); the class is shared by every terminal of a renderer.
function patchBlink(m){
  var proto=m&&Object.getPrototypeOf(m);if(!proto||typeof proto._restartInterval!=='function')return;
  if(!proto._wbBlink){
    proto._wbBlink=1;LK.blinkProtos.push(proto);
    proto._restartInterval=function(e){
      var self=this,w=this._coreBrowserService.window,ms=blinkMs();if(e==null)e=ms;
      function frame(){self._animationFrame=w.requestAnimationFrame(function(){self._renderCallback();self._animationFrame=void 0;});}
      if(this._blinkInterval){w.clearInterval(this._blinkInterval);this._blinkInterval=void 0;}
      this._blinkStartTimeout=w.setTimeout(function(){
        if(self._animationTimeRestarted){var r=ms-(Date.now()-self._animationTimeRestarted);self._animationTimeRestarted=void 0;if(r>0){self._restartInterval(r);return;}}
        self.isCursorVisible=false;frame();
        self._blinkInterval=w.setInterval(function(){
          if(self._animationTimeRestarted){var r=ms-(Date.now()-self._animationTimeRestarted);self._animationTimeRestarted=void 0;self._restartInterval(r);return;}
          self.isCursorVisible=!self.isCursorVisible;frame();
        },ms);
      },e);
    };
  }
  if(m._wbMs!==blinkMs()&&typeof m.resume==='function'&&!m.isPaused){m._wbMs=blinkMs();try{m.resume();}catch(_e){}}
}
// xterm.js's DOM renderer blinks with a CSS animation, visible for half of its 1 s cycle.
var blinkStyle=null;
function applyBlinkCss(){
  if(!blinkStyle){blinkStyle=document.createElement('style');blinkStyle.id='wb-blink-style';document.head.appendChild(blinkStyle);}
  blinkStyle.textContent='.xterm .xterm-cursor.xterm-cursor-blink{animation-duration:'+(2*blinkMs())+'ms!important}';
}
function blinkManager(s){
  try{
    var r=s.webgl&&s.webgl._renderer;if(r&&r._cursorBlinkStateManager)return r._cursorBlinkStateManager.value;
    var rs=s.term._core._renderService,cr=rs&&rs._renderer&&rs._renderer.value,layers=cr&&cr._renderLayers;
    if(layers)for(var i=0;i<layers.length;i++)if(layers[i]._cursorBlinkStateManager)return layers[i]._cursorBlinkStateManager.value;
  }catch(_e){}
  return null;
}
// A line height below 100 %: xterm.js refuses one under 1 through its options, so it is written
// past them (its renderers read the raw value) and announced as a change.
function lineHeightFor(base){var v=+PR.get('lineHeight')||0;return base===1&&v<0?Math.max(.5,Math.round((1+v/100)*100)/100):base;}
function setLineHeight(term,lh){
  try{
    if(term.options.lineHeight===lh)return;
    if(lh>=1){term.options.lineHeight=lh;return;}
    var os=term._core.optionsService;os.rawOptions.lineHeight=lh;os._onOptionChange.fire('lineHeight');
  }catch(e){P0.log('look:lineHeight',e);}
}
var P0={log:typeof _wbLogError==='function'?_wbLogError:function(){}};
// Selection colours and Glass's neutral pane surface, over the page's theme.
function themeOverrides(base){
  var o={},fg=look('selectionFg'),bg=look('selectionBg'),glass=look('interfaceStyle')==='glass';
  if(glass){var n=neutralPane(PR.isDark());o.background=n;o.cursorAccent=n;}
  var cellBg=o.background||base.background,cellFg=base.foreground;
  // xterm.js colours a selection one way for every cell: "the cell's own colour" is the theme's
  // default foreground or background, which is what most cells have.
  if(fg==='cellForeground')o.selectionForeground=cellFg;else if(fg==='cellBackground')o.selectionForeground=cellBg;
  if(bg==='cellForeground')o.selectionBackground=cellFg;else if(bg==='cellBackground')o.selectionBackground=cellBg;
  return o;
}
// WorkspaceInterfaceAppearance.neutralPaneRGB (pane glass off).
function neutralPane(dark){return dark?'#303033':(look('tint')!==false?'#f8f8fa':'#fbfbfb');}
function applyTheme(s){
  var t=s.term,base=G._wbGetXtermTheme?G._wbGetXtermTheme():t.options.theme,o=themeOverrides(base||{});
  var keys=Object.keys(o),cur=t.options.theme||{};
  if(!keys.length&&!s._wbThemed)return;
  var want=Object.assign({},base,o);
  if(s._wbThemed&&!keys.length){s._wbThemed=false;}else s._wbThemed=true;
  if(Object.keys(want).some(function(k){return cur[k]!==want[k];}))try{t.options.theme=want;}catch(e){P0.log('look:theme',e);}
}
// The Option key (TerminalOptionKey): Sends Alt makes it Meta, Left / Right sends Alt follow the
// key held (tracked below), Automatic sends Alt on a U.S. or ABC layout (what Chromium's keyboard
// map tells; elsewhere Option composes, as before).
var optionHeld='',usLayout=false;
function optionIsMeta(){
  switch(look('optionKey')){
    case 'sendsAlt':return true;
    case 'leftSendsAlt':return optionHeld==='AltLeft';
    case 'rightSendsAlt':return optionHeld==='AltRight';
    case 'automatic':return usLayout;
  }
  return false;
}
try{if(navigator.keyboard&&navigator.keyboard.getLayoutMap)navigator.keyboard.getLayoutMap().then(function(m){
  usLayout=m.get('KeyQ')==='q'&&m.get('KeyZ')==='z'&&m.get('KeyY')==='y'&&m.get('Semicolon')===';'&&m.get('Quote')==="'"&&m.get('BracketLeft')==='['&&m.get('Backquote')==='`'&&m.get('Equal')==='=';
  eachSession(termExtras);}).catch(function(){});}catch(_e){}
function onOptionKey(e){
  if(e.code!=='AltLeft'&&e.code!=='AltRight')return;
  var next=e.type==='keydown'?e.code:'';if(next===optionHeld)return;optionHeld=next;
  if(/^(left|right)SendsAlt$/.test(look('optionKey')))eachSession(function(s){try{s.term.options.macOptionIsMeta=optionIsMeta();}catch(_e){}});
}
document.addEventListener('keydown',onOptionKey,true);document.addEventListener('keyup',onOptionKey,true);
window.addEventListener('blur',function(){if(optionHeld){optionHeld='';eachSession(function(s){try{s.term.options.macOptionIsMeta=optionIsMeta();}catch(_e){}});}});
function setOpt(o,k,v){if(o[k]!==v)o[k]=v;}
function termExtras(s){
  var t=s&&s.term;if(!t||s.disposed)return;
  if(LK.sessions.indexOf(s)<0)LK.sessions.push(s);
  var o=t.options,bi=look('boldItalic');
  try{
    setOpt(o,'minimumContrastRatio',look('textContrast')!==false?CONTRAST_RATIO:1);
    // Bold draws at the regular weight for Italic only and Neither; "If the font has them" lets
    // the browser fake a missing face, as Always does.
    setOpt(o,'fontWeightBold',bi==='italicOnly'||bi==='neither'?'normal':'bold');
    setOpt(o,'smoothScrollDuration',look('smoothScrolling')?SMOOTH_SCROLL_MS:0);
    setOpt(o,'macOptionIsMeta',optionIsMeta());
    // Force Cursor Style turned on: the chosen shape again, over one a program asked for.
    if(look('forceCursor')===true)setOpt(o,'cursorStyle',PR.get('cursorStyle')||'block');
  }catch(e){P0.log('look:options',e);}
  s._wbNoItalic=bi==='boldOnly'||bi==='neither';
  if(!s._wbHooks&&s.opened&&t._core){
    s._wbHooks=true;
    try{
      // Italic off: SGR 3 becomes 23 (not italic) before xterm.js reads it; the parameters
      // after 38, 48 and 58 are colours, not attributes.
      t._core.registerCsiHandler({final:'m'},function(params){
        if(!s._wbNoItalic||!params||!params.params)return false;
        var p=params.params;
        for(var i=0;i<params.length;i++){
          var v=p[i];
          if((v===38||v===48||v===58)&&!(params.hasSubParams&&params.hasSubParams(i))){i+=p[i+1]===5?2:p[i+1]===2?4:0;continue;}
          if(v===3)p[i]=23;
        }
        return false;
      });
      // Force Cursor Style: a program's DECSCUSR (CSI Ps SP q) is ignored.
      t.parser.registerCsiHandler({intermediates:' ',final:'q'},function(){return look('forceCursor')===true;});
      // Copy on selection: what the mouse selected goes to the clipboard when the button is up.
      if(t.element)t.element.addEventListener('mouseup',function(){
        if(look('copyOnSelect')===true&&t.hasSelection()){var text=t.getSelection();if(text)setTimeout(function(){copyToClipboard(text);},0);}
      });
    }catch(e){P0.log('look:hooks',e);}
  }
  // Menlo (the app's and the page's default) and its kin have no ligatures: no joiner to run.
  var lig=look('ligatures')!==false&&!/^(Menlo|Monaco|Courier New|SF Mono)$/.test(PR.get('fontFamily')||'Menlo');
  if(lig&&s._wbJoiner==null&&s.opened){try{s._wbJoiner=t.registerCharacterJoiner(ligatureRanges);}catch(e){s._wbJoiner=-1;P0.log('look:ligatures',e);}}
  else if(!lig&&s._wbJoiner!=null){try{if(s._wbJoiner>=0)t.deregisterCharacterJoiner(s._wbJoiner);}catch(_e){}s._wbJoiner=null;}
  setLineHeight(t,lineHeightFor(s.lineHeightBase||1));
  applyTheme(s);
  patchBlink(blinkManager(s));
}
function copyToClipboard(text){
  try{if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(text).catch(function(){if(typeof _doCopy==='function')_doCopy(text);});return;}}catch(_e){}
  if(typeof _doCopy==='function')_doCopy(text);
}
// Every terminal of the page: the panes it shows (desktop layout) and the primary one.
function eachSession(fn){
  var seen=[];
  function one(s){if(s&&s.term&&!s.disposed&&seen.indexOf(s)<0){seen.push(s);try{fn(s);}catch(e){P0.log('look:each',e);}}}
  LK.sessions=LK.sessions.filter(function(s){return !s.disposed;});
  LK.sessions.forEach(one);
  var pal=G._wbPal,tree=pal&&pal.tree();
  if(tree&&tree.sessions)tree.sessions.forEach(function(se){se.tabs.forEach(function(tb){tb.panes.forEach(function(p){var e=pal.entry(p.id);one(e&&e.session);});});});
  one(G._wbPrimarySession);
}
if(typeof FugueTerminalSession==='function'){
  var FTS=FugueTerminalSession.prototype;
  var ftsOpen=FTS.open,ftsPrefs=FTS.applyPrefs,ftsSpacing=FTS._resetGridSpacing,ftsLH=FTS.setLineHeight;
  FTS.open=function(){var r=ftsOpen.apply(this,arguments);termExtras(this);return r;};
  FTS.applyPrefs=function(){var r=ftsPrefs.apply(this,arguments);termExtras(this);return r;};
  // The page keeps its base line height (1 or more); the real one is set right after, so the
  // page's own comparison never writes 1 over it.
  FTS._resetGridSpacing=function(){
    var base=this.lineHeightBase,want=lineHeightFor(base);
    if(want!==base&&this.term){this.lineHeightBase=this.term.options.lineHeight;try{ftsSpacing.apply(this,arguments);}finally{this.lineHeightBase=base;}setLineHeight(this.term,want);return;}
    return ftsSpacing.apply(this,arguments);
  };
  FTS.setLineHeight=function(lh){var r=ftsLH.apply(this,arguments);if(this.term)setLineHeight(this.term,lineHeightFor(lh));return r;};
}
var TERM_KEYS=/^(fontFamily|interfaceStyle|tint|selectionFg|selectionBg|copyOnSelect|ligatures|boldItalic|forceCursor|optionKey|textContrast|smoothScrolling|colorScheme|lightTheme|darkTheme)$/;
PR.onChange(function(_p,keys){
  if(keys.some(function(k){return TERM_KEYS.test(k);}))eachSession(termExtras);
  // The blink rate: the managers pick it up when they restart.
  if(keys.some(function(k){return k==='cursorBlink'||k==='blinkMs';})){applyBlinkCss();eachSession(function(s){patchBlink(blinkManager(s));});}
});
if(G._wbOnThemeApplied)G._wbOnThemeApplied(function(){eachSession(function(s){s._wbThemed=true;applyTheme(s);});});
eachSession(function(s){termExtras(s);if((+PR.get('lineHeight')||0)<0&&s.refitNow){try{s.settledGridKey='';s.fixedCellCache={};s.applyAutoFontSize();s.refitNow();}catch(_e){}}});
applyBlinkCss();
var LK0=G._wbLook||(G._wbLook={});LK0.look=look;LK0.termExtras=termExtras;LK0.eachSession=eachSession;LK0.blinkMs=blinkMs;LK0.lineHeightFor=lineHeightFor;

if(!G._wbPal)return;

// ── The page side of the palette ──
var P=Object.create(G._wbPal);
// The browser window or tab back in front: the terminals on screen take the PTY size, as the app's
// window made key does (the page's takeGrids; a window merely uncovered is not focused).
function gridOnReturn(){if(!document.hidden&&document.hasFocus())P.takeGrids();}
window.addEventListener('focus',gridOnReturn);document.addEventListener('visibilitychange',gridOnReturn);

// ── Activity's rows and programs' notifications, as the app's settings say ──
// Include Idle Processes in Activity: a pane whose program reported idle itself (the tree's
// `idle`) is listed with Done, as the app groups it; Show Each Process in Tabs off: one row per
// tab, its pane most in need first (blocked, failed, working, done: the app's rollup order).
var ACT_RANK={blocked:0,error:1,working:2,done:3};
G._wbActRows=function(out,needle){
  var on=function(k){return PR.get(k)!==false;},t=P.tree();
  if(on('includeIdleProcesses')&&t)t.sessions.forEach(function(s){s.tabs.forEach(function(tab){tab.panes.forEach(function(p){
    var title=p.title||tab.title;
    if(!p.idle||typeof p.exited==='number'||(needle&&title.toLowerCase().indexOf(needle)<0&&s.name.toLowerCase().indexOf(needle)<0))return;
    out.push({pane:p,tab:tab,session:s,title:title,group:'done'});});});});
  if(on('showProcessesInActivity'))return out;
  var best={};
  out.forEach(function(r){var b=best[r.tab.id];if(!b||ACT_RANK[r.group]<ACT_RANK[b.group])best[r.tab.id]=r;});
  return Object.keys(best).map(function(k){var r=best[k];return {pane:r.pane,tab:r.tab,session:r.session,title:r.tab.title||r.title,group:r.group};});
};
// ── Activity (WorkspaceActivity.swift, WorkspaceView.swift): the Activity panel under the eye with
// tabs above, and the sidebar's priority list with a side tab style. ──
// The panel (WorkspaceActivityView) lists the current session's tabs in tab order under Blocked /
// Failed / Working / Done, selects the first row as it opens and keeps the keys (↑ ↓ ↩ esc) without
// focusing its Filter, which matches a row's title, the session's name or the pane's path. The
// sidebar list is one row per tab (the tab's state, sidebarActivityState), filtered as the sidebar
// filters tabs; with no row the page draws the session list's empty state instead.
var ACT_CSS='@media (min-width:900px) and (pointer:fine){'+[
'.dk-card.pop.dk-act-pop{width:300px;border-radius:10px;padding:4px 5px 5px;background:var(--wt-raised);left:auto;top:auto}',
'.dk-act-pop .dk-list{padding:0;max-height:360px}',
'.dk-act-group{height:26px;display:flex;align-items:center;gap:6px;padding:0 12px;font:500 11px var(--dk-font);color:rgba(var(--wt-fg-rgb),.5);user-select:none}',
'.dk-act-badge{width:5px;height:5px;border-radius:50%;background:rgb(183,80,86)}',
'.dk-act-row{display:flex;align-items:center;gap:9px;height:44px;padding:0 8px 0 10px;border-radius:10px;color:var(--wt-fg);position:relative}',
'.dk-act-row.side{height:46px;margin:0 9px;padding:0 12.5px 0 11px;gap:7px}',
'.dk-act-row .nav-icon-stack{flex:0 0 20px}',
'.dk-act-text{flex:1 1 auto;min-width:0;display:flex;flex-direction:column;gap:2px}',
'.dk-act-title{font:13px/16px var(--dk-font);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.dk-act-l2{display:flex;align-items:center;gap:6px;font:500 11px/13px var(--dk-font);color:rgba(var(--wt-fg-rgb),.5);white-space:nowrap}',
'.dk-act-l2 .dk-act-sess{flex:0 1 auto;min-width:0;overflow:hidden;text-overflow:ellipsis}',
'.dk-act-l2 .dk-act-sp{flex:1 1 auto}',
'.dk-act-todo{opacity:.62;font-variant-numeric:tabular-nums}',
'.dk-act-close{display:none;width:22px;height:22px;border:0;padding:0;background:none;color:inherit;align-items:center;justify-content:center;margin-left:auto}',
'.dk-act-close svg{width:9px;height:9px}',
'.dk-act-close svg *{fill:none;stroke:currentColor;stroke-width:1.6;stroke-linecap:round}',
'.dk-act-row:hover .dk-act-close{display:inline-flex}',
'.dk-act-row:hover .dk-act-age,.dk-act-row:hover .dk-act-todo{display:none}',
'.dk-act-row.sel{background:var(--wt-accent);color:var(--wt-accent-fg)}',
'.dk-act-row.sel .dk-act-l2{color:var(--wt-accent-fg);opacity:.8}',
'.dk-act-empty{min-height:40px;display:flex;align-items:center;justify-content:center;font:12px var(--dk-font);color:var(--wt-sec);padding:0 12px;text-align:center}',
'.dk-act-filter{display:flex;align-items:center;gap:6px;height:30px;margin-top:6px;padding:0 8px;border-radius:15px;background:rgba(var(--wt-fg-rgb),.05)}',
'.dk-act-filter input{flex:1;min-width:0;border:0;outline:none;background:transparent;color:var(--wt-fg);font:12px var(--dk-font)}',
'.dk-act-filter input::placeholder{color:rgba(var(--wt-fg-rgb),.5)}',
'.dk-act-group.side{height:26px;align-items:flex-start;padding:1.5px 10px 0 22px;line-height:14px}',
'.dk-act-group.side~.dk-act-group.side{margin-top:6px}',
'.dk-act-group.side .dk-act-badge{margin-top:4.5px}',
'.dk-act-row.side .nav-icon-stack{width:20px;height:20px}',
'.dk-act-row.side .nav-icon-stack .nav-icon-tile{top:1px;left:1px;width:18px;height:18px}',
'.dk-act-row.side.sel{background:var(--wt-sel-tab);color:var(--wt-fg);box-shadow:inset 0 0 0 1px var(--wt-border-solid),0 1px 2px rgba(0,0,0,.04)}',
'.dk-act-row.side.sel .dk-act-l2{color:rgba(var(--wt-fg-rgb),.5);opacity:1}',
'.dk-act-l1{display:flex;align-items:center;gap:6px;min-width:0}',
'.dk-act-l1 .dk-act-title{flex:1 1 auto;min-width:0}',
'.dk-act-l1 .nav-working-dots{flex:0 0 14px}',
'.dk-act-pop:focus{outline:none}',
'.dk-act-filter svg{width:14px;height:14px;flex:0 0 14px;color:var(--wt-sec)}',
'.dk-act-filter svg *{fill:none;stroke:currentColor;stroke-width:1.3;stroke-linecap:round}'
].join('\n')+'}';
var ACT_GROUPS=[['blocked','dkBlocked'],['error','dkFailed'],['working','dkWorking'],['done','dkDoneGroup']];
var actCssDone=false;
var ACT_SVG={filter:'<svg viewBox="0 0 15 15" aria-hidden="true"><circle cx="7.5" cy="7.5" r="6.9"/><path d="M4.3 5.6h6.4M5.5 7.6h4M6.7 9.6h1.6"/></svg>',
  x:'<svg viewBox="0 0 11 11" aria-hidden="true"><path d="M2.5 2.5l6 6M8.5 2.5l-6 6"/></svg>'};
function actCss(){
  if(actCssDone)return;actCssDone=true;P.ensureCss();
  var st=el('style');st.id='act-style';st.textContent=ACT_CSS;document.head.appendChild(st);
}
// The current session's rows (Include Idle Processes and Show Each Process in Tabs applied), in tab order.
function actPanelItems(){
  var cur=P.currentSession(),out=[],ord={};if(!cur)return out;
  cur.tabs.forEach(function(t,ti){t.panes.forEach(function(p,pi){ord[p.id]=ti*1000+pi;
    if(p.activity&&typeof p.exited!=='number')out.push({pane:p,tab:t,session:cur,title:p.title||t.title,group:p.activity});});});
  out=G._wbActRows(out,'').filter(function(r){return r.session.id===cur.id;});
  return out.sort(function(a,b){return ord[a.pane.id]-ord[b.pane.id];});
}
function actRid(r){return r.tab.id+'/'+r.pane.id;}
function actRowEl(r,side){
  var row=el('div','dk-act-row'+(side?' side':''));row.setAttribute('data-pane',r.pane.id);
  var icons=side&&r.tab.icons&&r.tab.icons.length?r.tab.icons:[r.pane.icon||'terminal'];
  // The panel's row shows the pane's icon alone (ProgramIconStack, one pane); the sidebar's, the tab's with its unseen dot.
  row.appendChild(P.iconStack(icons,side?{unseen:r.pane.unseen||''}:{}));
  var text=el('div','dk-act-text'),l1=el('span','dk-act-l1'),l2=el('span','dk-act-l2');
  l1.appendChild(el('span','dk-act-title',r.title));
  if(side&&r.group==='working')l1.appendChild(P.dots());
  l2.appendChild(el('span','dk-act-sess',side&&r.group==='blocked'?P.L('dkWaiting'):r.session.name));
  l2.appendChild(el('span','dk-act-sp'));
  if(r.pane.todos)l2.appendChild(el('span','dk-act-todo','☑ '+r.pane.todos.done+'/'+r.pane.todos.total));
  l2.appendChild(el('span','dk-act-age',P.ageText(r.pane.since)));
  // A sidebar row is the tab's row (Close Tab); a panel row closes its pane when that leaves a tab.
  var canClose=side||r.tab.panes.length>1||r.session.tabs.length>1;
  if(canClose){
    var x=el('button','dk-act-close');x.type='button';x.innerHTML=ACT_SVG.x;x.setAttribute('data-tip',P.L(side?'dkCloseTab':'dkCloseActivityPane'));
    x.addEventListener('click',function(e){e.stopPropagation();if(side)P.closeTabAsk(r.tab);else{P.closeAct(false);P.closePaneAsk(r.pane.id);}});
    l2.appendChild(x);
  }
  text.appendChild(l1);text.appendChild(l2);row.appendChild(text);
  row.addEventListener('click',function(){if(side)P.open(P.tabTarget(r.tab));else{P.closeAct(false);P.open(r.pane.id);}});
  return row;
}
function actPaint(a){
  [].forEach.call(a.list.querySelectorAll('.dk-act-row'),function(n,k){n.classList.toggle('sel',!!a.flat[k]&&actRid(a.flat[k])===a.sel);});
}
function actRender(){
  var a=P.actPop();if(!a)return;
  var all=actPanelItems(),q=a.input.value.trim().toLowerCase(),list=a.list,flat=[],h=0;
  var shown=all.filter(function(r){return !q||[r.title,r.session.name,r.pane.path].some(function(v){return String(v||'').toLowerCase().indexOf(q)>=0;});});
  list.textContent='';
  if(!shown.length)list.appendChild(el('div','dk-act-empty',P.L(all.length?'dkNoMatching':'dkNoActivity')));
  ACT_GROUPS.forEach(function(g){
    var rows=shown.filter(function(r){return r.group===g[0];});if(!rows.length)return;
    list.appendChild(el('div','dk-act-group',P.L(g[1])));h+=26;
    rows.forEach(function(r){
      var row=actRowEl(r,false);flat.push(r);h+=44;
      row.addEventListener('mouseenter',function(){
        if(a.sel!==actRid(r)){a.sel=actRid(r);actPaint(a);}
        P.actHover(r.tab,a.card.getBoundingClientRect(),r.session.name,Math.round(row.getBoundingClientRect().top));
      });
      list.appendChild(row);
    });
  });
  a.flat=flat;
  var ids=flat.map(actRid);if(ids.indexOf(a.sel)<0)a.sel=ids[0]||null;
  actPaint(a);
  list.style.height=flat.length?Math.min(360,h)+'px':'';
}
function actKey(e){
  var a=P.actPop();if(!a)return;
  if(e.key==='Escape'){e.preventDefault();e.stopPropagation();P.closeAct(true);return;}
  if(e.metaKey||e.ctrlKey||e.altKey)return;
  var ids=a.flat.map(actRid),i=ids.indexOf(a.sel);
  if(e.key==='ArrowDown'||e.key==='ArrowUp'){
    e.preventDefault();if(!ids.length)return;
    a.sel=ids[Math.max(0,Math.min(ids.length-1,(i<0?0:i)+(e.key==='ArrowDown'?1:-1)))];actPaint(a);
    var n=a.list.querySelectorAll('.dk-act-row')[ids.indexOf(a.sel)];if(n&&n.scrollIntoView)n.scrollIntoView({block:'nearest'});
  }else if(e.key==='Enter'){e.preventDefault();var r=a.flat[i<0?0:i];if(r){P.closeAct(false);P.open(r.pane.id);}}
}
function actOpen(anchor){
  actCss();
  var card=el('div','dk-card pop dk-act-pop'),list=el('div','dk-list'),filter=el('div','dk-act-filter'),input=el('input');
  filter.innerHTML=ACT_SVG.filter;input.type='text';input.placeholder=P.L('dkFilter');filter.appendChild(input);
  card.appendChild(list);card.appendChild(filter);card.tabIndex=-1;
  var a={card:card,list:list,input:input,sel:null,flat:[]};P.actPop(a);
  document.body.appendChild(card);
  var r=anchor.getBoundingClientRect(),w=300,left=Math.max(8,Math.min(P.vp().w-w-8,r.left+r.width/2-w/2));
  card.style.left=left+'px';card.style.top=(r.bottom+13)+'px';card.style.setProperty('--dk-arrow',(r.left+r.width/2-left)+'px');
  actRender();
  input.addEventListener('input',function(){a.sel=null;actRender();});
  card.addEventListener('keydown',actKey);
  setTimeout(function(){try{card.focus({preventScroll:true});}catch(_e){card.focus();}},0);
}
function actSide(c,q){
  actCss();
  var rows=[],t=P.tree();
  t.sessions.forEach(function(s){s.tabs.forEach(function(tab){
    var live=tab.muted?[]:tab.panes.filter(function(p){return p.activity&&typeof p.exited!=='number';}),best=null;
    if(!live.length||q&&!P.tabMatches(tab,q.trim().toLowerCase(),s))return;
    live.forEach(function(p){if(!best||ACT_RANK[p.activity]<ACT_RANK[best.activity]||p.activity===best.activity&&(p.since||0)>(best.since||0))best=p;});
    rows.push({tab:tab,session:s,pane:best,title:tab.title,group:best.activity});
  });});
  if(!rows.length)return false;
  var here=P.shownTab();
  ACT_GROUPS.forEach(function(g){
    var rs=rows.filter(function(r){return r.group===g[0];});if(!rs.length)return;
    var head=el('div','dk-act-group side');head.appendChild(el('span',null,P.L(g[1])));
    if(g[0]==='blocked')head.appendChild(el('span','dk-act-badge'));
    c.appendChild(head);
    rs.forEach(function(r){var row=actRowEl(r,true);if(here&&here.id===r.tab.id)row.classList.add('sel');c.appendChild(row);});
  });
  return true;
}
G._wbAct={open:actOpen,render:actRender,side:actSide};
// Enable Terminal Notifications: a program's OSC 9 / 777 notification (the server's `notify`) as
// a browser notification, unless the tab is muted; clicking it shows the pane. A page hears it on
// each of its terminals' sockets: once is enough.
var notified={};
G._wbCtl=function(m){
  if(m.type!=='notify'||notified[m.id]||PR.get('terminalNotifications')===false||typeof Notification==='undefined'||Notification.permission!=='granted')return;
  notified[m.id]=1;
  var at=P.locateId(m.pane);
  if(!at||at.tab.muted)return;
  try{var n=new Notification(m.title||at.pane.title,{body:m.body||'',tag:'fugue-osc-'+m.id});
    n.onclick=function(){try{window.focus();}catch(_e){}P.open(m.pane);n.close();};}catch(_e){}
};
// An Activity on screen shows a change of either at once.
var actKeys=function(){return [PR.get('includeIdleProcesses'),PR.get('showProcessesInActivity')].join();},actWas=actKeys();
PR.onChange(function(){var k=actKeys();if(k!==actWas&&G._wbNavChanged){actWas=k;G._wbNavChanged();}actWas=k;});
P.canSplit=function(pin){
  var r=P.paneRect(P.focusedPaneId());if(!r||P.shownZoom())return false;
  var min=P.minimumPaneSize(),cols=(r.width-8)/2>=min.w,rows=(r.height-8)/2>=min.h;
  return pin==='splitBestFit'?(cols||rows):(pin==='splitColumns'||pin==='splitLeft')?cols:rows;
};
function others(){var t=P.tree(),cur=P.currentSession();return t?t.sessions.filter(function(s){return !cur||s.id!==cur.id;}):[];}
P.hasOtherExpanded=function(){var c=P.collapsed();return others().some(function(s){return !c[s.id];});};
P.collapseOthers=function(){P.collapsed(others().map(function(s){return s.id;}));};
P.switchSession=function(s){var cur=P.currentSession();if(cur&&cur.id===s.id){P.focusActivePaneTerm();return;}var t=s.tabs.filter(function(x){return x.id===s.active;})[0]||s.tabs[0];if(t)P.open(P.tabTarget(t));};
P.cycleSession=function(d){var ss=P.tree()&&P.tree().sessions||[],n=ss.length;if(n<2)return;var i=Math.max(0,ss.indexOf(P.currentSession()));P.switchSession(ss[(i+d+n)%n]);};
P.cycleTab=function(d){var at=P.locate(),s=P.currentSession();if(!s||s.tabs.length<2)return;var i=at?s.tabs.indexOf(at.tab):0,n=s.tabs.length;P.open(P.tabTarget(s.tabs[((i<0?0:i)+d+n)%n]));};
P.gridToggle=function(){if(G._wbGridModeClick)G._wbGridModeClick();};
P.withTerm=function(id,fn){var t=P.term(id);if(t){try{fn(t);}catch(e){P.log('pal:term',e);}}};
P.focusFilter=function(){if(!P.sidebarOpen())P.toggleSidebar();if(P.filterBtn)P.filterBtn.click();};
P.movePane=function(from,to){P.api('POST',{action:'movePane',pane:from,target:to,edge:'swap'}).then(function(j){if(j&&j.focusPane)P.setFocused(j.focusPane);return P.refresh();}).then(function(){P.syncPaneStage();}).catch(P.fail);};
P.displayPath=function(p){return p;};
P.themeId=function(dark){return G._wbThemeId(dark);};
P.menu=function(items,x,y){if(G._wbDesktop)G._wbDesktop.menu(items,x,y);};
P.newTabAt=function(path,sid){var s=sid&&P.findSession(sid)||P.currentSession();if(s)P.act({action:'newTab',session:s.id,launch:P.shellLaunchId(),cwd:path});};
// The monospaced families this browser has: a browser lists no fonts, so each candidate is measured.
var FONT_CANDIDATES=['Menlo','Monaco','SF Mono','JetBrains Mono','Fira Code','Cascadia Code','Source Code Pro','IBM Plex Mono','Hack','Consolas','Courier New','Ubuntu Mono','DejaVu Sans Mono','Roboto Mono','Inconsolata','Iosevka'],fontCheck=null;
P.fontFamilies=function(current){
  if(!fontCheck){
    var c=document.createElement('canvas').getContext('2d'),probe='mmmmmmmmmmlli10OO@#',base={};
    ['monospace','serif'].forEach(function(f){c.font='72px '+f;base[f]=c.measureText(probe).width;});
    fontCheck=FONT_CANDIDATES.filter(function(name){return ['monospace','serif'].some(function(f){c.font='72px "'+name+'",'+f;return c.measureText(probe).width!==base[f];});});
  }
  var out=fontCheck.slice();if(current&&out.indexOf(current)<0)out.push(current);
  return out.sort(function(a,b){return a.localeCompare(b,undefined,{sensitivity:'base'});});
};
var css=[
'#pal{position:fixed;z-index:320;top:92px;left:calc(50% - 165px);width:330px;border-radius:14px;color:var(--wt-fg);font:13px/1.2 var(--dk-font);',
'  background:rgba(var(--dk-mat),var(--dk-mat-a));-webkit-backdrop-filter:blur(30px) saturate(1.6);backdrop-filter:blur(30px) saturate(1.6);',
'  box-shadow:inset 0 0 0 1px rgba(255,255,255,.5),0 12px 30px rgba(0,0,0,.2);--dk-mat:214,217,221;--dk-mat-a:.6;--pal-primary:0,0,0;',
'  transform-origin:top center;opacity:0;transform:scale(.98);transition:opacity .15s ease-out,transform .15s ease-out;pointer-events:none}',
'html[data-appearance="dark"] #pal{--dk-mat:40,40,42;--pal-primary:255,255,255;box-shadow:inset 0 0 0 1px rgba(255,255,255,.14),0 12px 30px rgba(0,0,0,.2)}',
'#pal.open{opacity:1;transform:none;pointer-events:auto}',
'#pal-scrim{position:fixed;inset:0;z-index:300;background:rgba(0,0,0,.1);opacity:0;pointer-events:none;transition:opacity .15s ease-out}',
'#pal-scrim.show{opacity:1}',
'body.dk-still #pal-scrim{transition:none}',
'body.dk-still #pal{transition:none}',
'#pal .pal-field{display:flex;align-items:center;gap:10px;height:30px;margin:6px 6px 4px;padding:0 10px;border-radius:9px;background:rgba(var(--pal-primary),.06)}',
'#pal .pal-field>svg{width:13px;height:13px;flex:0 0 13px;color:var(--wt-sec)}',
'#pal .pal-field>svg *{fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round}',
'#pal .pal-chip{flex:0 0 auto;font:600 11px/1 var(--dk-font);color:rgba(var(--wt-fg-rgb),.85);padding:3px 6px;border-radius:5px;background:rgba(var(--pal-primary),.08);white-space:nowrap}',
'#pal input{flex:1;min-width:0;height:20px;border:0;outline:none;background:transparent;color:var(--wt-fg);font:14px var(--dk-font);padding:0}',
'#pal input::placeholder{color:var(--wt-ter)}',
'#pal .pal-list{overflow-y:auto;scrollbar-width:none;overscroll-behavior:contain}',
'#pal .pal-list::-webkit-scrollbar{display:none}',
'#pal .pal-rows{position:relative;display:flex;flex-direction:column;gap:2px;padding:4px 6px}',
// A section title is a 14 pt line; a list of more than 40 rows (the app's lazy stack, measured in
// its captures) starts 4 pt higher.
'#pal .pal-sec{font:600 11px/14px var(--dk-font);color:var(--wt-ter);padding:8px 12px 2px;user-select:none}',
'#pal .pal-sec.first{padding-top:2px}',
'#pal .pal-rows.lazy .pal-sec.first{margin-top:-4px}',
'#pal .pal-row{display:flex;align-items:center;gap:8px;min-height:28px;padding:0 10px;border-radius:8px;white-space:nowrap;cursor:default}',
'#pal .pal-row.sel{background:var(--wt-accent);color:var(--wt-accent-fg)}',
// A command only the Mac app has, as the app draws a menu item it cannot run; a key the browser keeps.
'#pal .pal-row.off{opacity:.4}','#pal .pal-row.kept:not(.sel) .pal-d{opacity:.45}',
'#pal .pal-tt{flex:0 1 auto;min-width:0;display:flex;flex-direction:column;gap:2px}',
'#pal .pal-t{overflow:hidden;text-overflow:ellipsis;line-height:16px}',
'#pal .pal-t b{font-weight:600;color:var(--wt-accent)}',
'#pal .pal-row.sel .pal-t b{color:inherit}',
'#pal .pal-sub{font-size:10px;line-height:12px;color:var(--wt-sec);white-space:normal;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}',
'#pal .pal-row.sel .pal-sub{color:inherit;opacity:.8}',
'#pal .pal-gap{flex:1 1 6px;min-width:6px}',
'#pal .pal-d{flex:0 0 auto;font-size:12px;color:var(--wt-ter)}',
'#pal .pal-row.sel .pal-d{color:inherit;opacity:.85}',
'#pal .pal-ck,#pal .pal-cv{flex:0 0 auto;width:11px;height:11px}',
'#pal .pal-ck *,#pal .pal-cv *{fill:none;stroke:currentColor;stroke-width:1.7;stroke-linecap:round;stroke-linejoin:round}',
'#pal .pal-ck{color:rgba(var(--wt-fg-rgb),.85)}',
'#pal .pal-cv{color:var(--wt-sec);width:7px}',
'#pal .pal-row.sel .pal-ck,#pal .pal-row.sel .pal-cv{color:inherit}',
'#pal .pal-ic{flex:0 0 16px;width:16px;height:16px}',
'#pal .pal-gp *{fill:none;stroke:currentColor;stroke-width:1.1;stroke-linecap:round}',
'#pal .pal-empty{color:var(--wt-sec);text-align:center;padding:20px;white-space:normal}',
'#pal .pal-div{height:1px;background:rgba(var(--wt-fg-rgb),.1);opacity:.6}',
'#pal .pal-foot{display:flex;align-items:center;justify-content:flex-end;gap:6px;height:34px;padding:0 12px;font-size:11px;color:var(--wt-sec)}',
'#pal .pal-foot .pal-cap{font-weight:500;padding:0 5px;min-width:22px;height:18px;box-sizing:border-box;display:inline-flex;align-items:center;justify-content:center;',
'  border-radius:4px;box-shadow:inset 0 0 0 .75px var(--pal-cap,rgba(128,128,128,.35))}',
'#pal .pal-foot .pal-act{margin-left:8px}',
// CommandPaletteView's recording hint (12 pt, accent keyboard) and back chevron; the path browser's hint line.
'#pal .pal-back{flex:0 0 auto;display:flex;align-items:center;justify-content:center;width:13px;height:20px;padding:0;margin:0;border:0;background:none;color:var(--wt-sec);cursor:default}',
'#pal .pal-back svg{width:9px;height:13px;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round}',
'#pal .pal-hint{display:flex;align-items:center;gap:8px;padding:0 19px 12px;font-size:12px;color:var(--wt-sec)}',
'#pal .pal-hint svg{flex:0 0 auto;width:15px;height:12px;fill:none;stroke:var(--wt-accent);stroke-width:1.3;stroke-linejoin:round}',
'#pal .pal-note{padding:5px 12px 6px;font-size:10.5px;color:var(--wt-ter,var(--wt-sec));white-space:nowrap;overflow:hidden;text-overflow:ellipsis}'
].join('\n');
var SVG={
  search:'<svg viewBox="0 0 13 13" aria-hidden="true"><circle cx="5.6" cy="5.6" r="4.4"/><path d="M8.9 8.9l3.2 3.2"/></svg>',
  check:'<svg class="pal-ck" viewBox="0 0 11 11" aria-hidden="true"><path d="M1.8 5.9l2.6 2.6 4.8-5.6"/></svg>',
  chev:'<svg class="pal-cv" viewBox="0 0 7 11" aria-hidden="true"><path d="M1.5 1.5l4 4-4 4"/></svg>',
  back:'<svg viewBox="0 0 9 13" aria-hidden="true"><path d="M7 1.5l-5 5 5 5"/></svg>',
  keyboard:'<svg viewBox="0 0 15 12" aria-hidden="true"><rect x="1" y="1.5" width="13" height="9" rx="1.8"/><path d="M3.6 4.4h.1M6.1 4.4h.1M8.6 4.4h.1M11.1 4.4h.1M3.6 6.4h.1M6.1 6.4h.1M8.6 6.4h.1M11.1 6.4h.1M5 8.4h5" stroke-linecap="round"/></svg>',
  // FugueCustomSymbols.globeBadgePlus, 14 pt.
  globePlus:'<svg class="pal-ic pal-gp" viewBox="0 0 16 16" aria-hidden="true"><mask id="pal-gbp"><rect width="16" height="16" style="fill:#fff;stroke:none"/><circle cx="4" cy="12" r="4.1" style="fill:#000;stroke:none"/></mask><g mask="url(#pal-gbp)"><circle cx="9.2" cy="6.8" r="6.1"/><ellipse cx="9.2" cy="6.8" rx="2.6" ry="6.1"/><path d="M3.1 6.8h12.2M4.1 3.6h10.2M4.1 10h10.2"/></g><path style="fill:currentColor;stroke:none" fill-rule="evenodd" d="M4 8.6a3.4 3.4 0 1 0 0 6.8a3.4 3.4 0 1 0 0-6.8zM3.35 10.3h1.3v1.05h1.05v1.3H4.65v1.05h-1.3v-1.05H2.3v-1.3h1.05z"/></svg>',
  doc:'<svg class="pal-ic pal-doc" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 1.8h5.2L12.6 5.2v8.3c0 .4-.3.7-.7.7H4c-.4 0-.7-.3-.7-.7V2.5c0-.4.3-.7.7-.7z" fill="#fff" stroke="#9a9a9e" stroke-width=".8"/><path d="M9.2 1.8v3.4h3.4" fill="none" stroke="#9a9a9e" stroke-width=".8"/></svg>',
  folder:'<svg class="pal-ic" viewBox="0 0 16 16" aria-hidden="true"><path d="M1.5 4.2c0-.8.6-1.4 1.4-1.4h3.3l1.5 1.5h5.4c.8 0 1.4.6 1.4 1.4v6.6c0 .8-.6 1.4-1.4 1.4H2.9c-.8 0-1.4-.6-1.4-1.4z" fill="#5ea6f0"/><path d="M1.5 6h13v6c0 .8-.6 1.4-1.4 1.4H2.9c-.8 0-1.4-.6-1.4-1.4z" fill="#7cbcf6"/></svg>'
};
// ── State: the open page, the query, the selection (CommandPaletteStore) ──
var root=null,scrim=null,input=null,chipEl=null,iconEl=null,backEl=null,hintEl=null,noteEl=null,listEl=null,rowsEl=null,footEl=null,divEl=null;
var st={open:false,page:null,query:'',sel:0,ret:null,rows:[],empty:'',lastMouse:null,dirs:null,dirSeq:0,closing:0};
function ensureDom(){
  if(root)return;
  P.ensureCss();
  var style=el('style');style.id='pal-style';style.textContent=css;document.head.appendChild(style);
  // The app dims the workspace by 10 % under its palette (WorkspaceView); clicks go through.
  scrim=el('div');scrim.id='pal-scrim';document.body.appendChild(scrim);
  root=el('div');root.id='pal';root.setAttribute('role','dialog');root.setAttribute('aria-label','Command Palette');
  var field=el('div','pal-field');
  iconEl=el('span');iconEl.innerHTML=SVG.search;iconEl=iconEl.firstChild;
  chipEl=el('span','pal-chip');
  input=el('input');input.type='text';input.spellcheck=false;input.autocomplete='off';input.setAttribute('aria-label','Command search');
  // Recording a shortcut: a back button in place of the magnifier, and the app's hint line.
  backEl=el('button','pal-back');backEl.type='button';backEl.setAttribute('aria-label',T('Back'));backEl.innerHTML=SVG.back;
  backEl.addEventListener('mousedown',function(e){e.preventDefault();});backEl.addEventListener('click',function(){cancel();focusInput();});
  field.appendChild(iconEl);field.appendChild(backEl);field.appendChild(chipEl);field.appendChild(input);
  hintEl=el('div','pal-hint');hintEl.innerHTML=SVG.keyboard;hintEl.appendChild(el('span'));
  noteEl=el('div','pal-note');
  listEl=el('div','pal-list');rowsEl=el('div','pal-rows');listEl.appendChild(rowsEl);
  divEl=el('div','pal-div');footEl=el('div','pal-foot');
  footEl.appendChild(el('span',null,T('Change Keybinding')));footEl.appendChild(el('span','pal-cap','⌘↩'));
  footEl.appendChild(el('span','pal-act',T('Action')));footEl.appendChild(el('span','pal-cap','↩'));
  root.appendChild(field);root.appendChild(hintEl);root.appendChild(listEl);root.appendChild(noteEl);root.appendChild(divEl);root.appendChild(footEl);
  document.body.appendChild(root);
  input.addEventListener('input',function(){setQuery(input.value,true);});
  input.addEventListener('keydown',onKey);
  listEl.addEventListener('mousemove',function(e){
    var at=e.clientX+','+e.clientY;if(at===st.lastMouse)return;st.lastMouse=at;
    var r=e.target.closest&&e.target.closest('.pal-row');if(!r)return;
    var i=+r.getAttribute('data-i');if(i!==st.sel&&st.rows[i]&&!st.rows[i].off){st.sel=i;paintSel();}
  });
  listEl.addEventListener('mousedown',function(e){e.preventDefault();});
  listEl.addEventListener('click',function(e){var r=e.target.closest&&e.target.closest('.pal-row');if(r)activate(+r.getAttribute('data-i'));});
  document.addEventListener('mousedown',function(e){
    if(!st.open||root.contains(e.target)||(e.target.closest&&e.target.closest('[data-act="palette"]')))return;
    var pg=st.page,draft=st.query.trim();
    if(pg&&pg.id==='rename'&&pg.kind==='session'&&draft&&renameRows(pg).length){close(false);submitRename(pg,draft);return;}
    close(false);
  },true);
}

// ── Context: what the root list's rules read (CommandPaletteView's `.filter`) ──
function ctx(){
  var tree=P.tree(),at=P.locate(),tab=at&&at.tab,session=at&&at.session||P.currentSession();
  var ids=P.shownIds()||[],focused=P.focusedPaneId();
  return {tree:tree,tab:tab,session:session,focused:focused,ids:ids,zoom:P.shownZoom(),side:P.isSideStyle(),prefs:PR.get()};
}
function sessionsOf(c){return c.tree&&c.tree.sessions||[];}
function tabsOf(c){return c.session?c.session.tabs:[];}
// Deck mode hides the terminals, their tabs and panes behind its own view: the settings that act
// only on those (looks, type, cursor, selection, tab and pane styles, titles, the terminal's
// Activity, its grid) are left out of the palette while it shows. Colour scheme, language,
// notifications, sounds and the status settings still act there.
var DECK_HIDDEN=['subpage.theme','subpage.interfaceStyle','toggleTintWithTheme','choice.terminalFont','choice.fontSize','choice.selectionForeground',
  'choice.selectionBackground','choice.copyOnSelection','toggleLigatures','choice.boldItalic','subpage.cursorStyle','subpage.optionKey','toggleForceCursor',
  'choice.blinkInterval','paneStyle.comfortable','paneStyle.compact','autobalanceSplits','toggleFocusFollowsMouse','toggleActiveBorder','tabStyle.above',
  'tabStyle.left','tabStyle.right','toggleTextContrast','toggleSplitHeaders','choice.tabIconCount','choice.tabIconColor','choice.sidebarTextSize',
  'choice.animationStyle','choice.inactiveFade','toggleFadeInactiveWindows','choice.lightTheme','choice.darkTheme','choice.characterSpacing','choice.lineHeight',
  'choice.horizontalPadding','choice.verticalPadding','toggleSmoothScrolling','toggleGeneratedTitles','toggleActivityInTabs','toggleIdleProcesses',
  'toggleProcessesInTabs','gridMode'];
function rootWhen(pin,c){
  if(DECK_HIDDEN.indexOf(pin)>=0&&document.body.classList.contains('deck-mode'))return false;
  var paneCount=c.tab?c.tab.panes.length:0,visible=c.zoom?1:c.ids.length;
  var focusedRules=['focusPaneDirection.0','focusPaneDirection.1','focusPaneDirection.2','focusPaneDirection.3','find','jumpToPreviousPrompt','jumpToNextPrompt','copyPaneID','clearTerminal',
    'resetTerminal','closePane','copyFromPane','pasteIntoPane','selectAllInPane','renamePane','agentRelay','newFloatingPane','scrollFocusedPageUp','scrollFocusedPageDown'];
  if(!c.focused&&focusedRules.indexOf(pin)>=0)return false;
  if(['closeTab','renameTab','moveTabTo'].indexOf(pin)>=0&&!c.tab)return false;
  if(['toggleSidebar','filterSidebar','showActivityBySession','showActivityByPriority'].indexOf(pin)>=0&&!c.side)return false;
  if(['previousPane','nextPane','focusPaneDirection.0','focusPaneDirection.1','focusPaneDirection.2','focusPaneDirection.3','balanceSplits','closePane'].indexOf(pin)>=0&&visible<2)return false;
  if(['splitColumns','splitLeft','splitRows','splitUp','splitBestFit'].indexOf(pin)>=0&&!P.canSplit(pin))return false;
  if(pin.indexOf('movePaneDirection.')===0&&!P.paneNeighbour(['left','right','up','down'][+pin.slice(-1)]))return false;
  if(pin==='moveTabLeft'&&!(c.tab&&P.tabMoveIndex(c.tab,c.session,-1)>=0))return false;
  if(pin==='moveTabRight'&&!(c.tab&&P.tabMoveIndex(c.tab,c.session,1)>=0))return false;
  if(pin==='zoomPane'&&!c.zoom&&paneCount<2)return false;
  // Go to Directory and Insert Path need a pane that takes input (canInsertPath).
  if((pin==='goToDirectory'||pin==='insertPath')&&!livePane(c.focused))return false;
  if(['nextSession','previousSession'].indexOf(pin)>=0&&sessionsOf(c).length<=1)return false;
  if(pin==='collapseOtherSessions'&&!(c.side&&P.sidebarOpen()&&P.hasOtherExpanded()))return false;
  if(['nextTab','previousTab'].indexOf(pin)>=0&&tabsOf(c).length<=1)return false;
  if(pin==='closeOtherPanes'&&paneCount<=1)return false;
  if(pin==='closeOtherTabs'&&tabsOf(c).length<=1)return false;
  if(pin==='floatPane'&&!(c.focused&&(P.layerOf(c.focused)||P.tiledCount(c.tab)>1)))return false;
  if((pin==='minimizeFloating'||pin==='minimizeAllFloating')&&!(c.tab&&c.tab.floating&&c.tab.floating.length))return false;
  if(pin==='movePaneToNewTab'&&!(c.focused&&paneCount>1))return false;
  if(pin==='movePaneToTab'&&!paneDestinations().length)return false;
  if(pin==='copyWebShellTabLink'&&!(c.tree&&c.tree.webShellLink&&c.focused))return false;
  if((pin==='copyWebShellURL'||pin==='openWebShellInBrowser')&&!(c.tree&&c.tree.webShellLink))return false;
  if((pin==='toggleSystemNotifications'||pin==='toggleTerminalNotifications')&&typeof Notification==='undefined')return false;
  return true;
}
function toggleOn(pin,c){
  switch(pin){
    case 'toggleFullScreen':return !!document.fullscreenElement;
    case 'toggleSplitHeaders':return c.prefs.paneHeaders!==false;
    case 'toggleActivityInTabs':return c.prefs.activityInTabs!==false;
    case 'toggleSystemNotifications':return P.notifyEnabled();
    case 'floatPane':return !!(c.focused&&P.layerOf(c.focused));
    case 'toggleActivitySounds':return c.prefs.playSounds!==false;
    case 'toggleSidebar':return P.sidebarOpen();
    case 'activity':return P.activityShown();
    // On while the page sizes the terminal itself: the row offers to follow the desktop again.
    case 'gridMode':return P.gridIsOwner();
  }
  if(LOOK_TOGGLES[pin])return lookPref(c.prefs,LOOK_TOGGLES[pin])!==false;
  return false;
}
// The value shown before a row's chevron ("0%", "On"); none on font, theme and cursor rows.
function mainValue(pin,c){
  var p=c.prefs;
  if(pin.indexOf('status.')===0)return statusOn(pin.slice(7),'enabled')?'On':'Off';
  switch(pin){
    case 'choice.lineHeight':return num(+p.lineHeight||0)+'%';
    case 'choice.characterSpacing':return num(+p.charSpacing||0)+(p.charSpacingUnit==='%'?'%':' px');
    case 'choice.horizontalPadding':return num(+p.paddingX)+' pt';
    case 'choice.verticalPadding':return num(+p.paddingY)+' pt';
    case 'choice.language':return languageLabel(p.language);
    case 'choice.animationStyle':return cap(p.animation||'snappy');
    // PaletteChoices.paletteMainListValue: the selected option's label.
    case 'choice.inactiveFade':case 'choice.tabIconColor':case 'choice.sidebarTextSize':{
      var lc=LOOK_CHOICES[pin.slice(7)],v=lookPref(p,lc[0]),o=lc[1].filter(function(x){return x[0]===v;})[0];
      return o?o[1]:null;
    }
    case 'choice.tabIconCount':return String(Math.min(lookPref(p,'tabIconCount'),P.isSideStyle()?3:5));
  }
  return null;
}
function languageLabel(v){return v==='en'?'English':v==='zh-Hans'?'简体中文':T('System');}
function statusOn(state,field){var v=PR.get()['status.'+state+'.'+field];return v!==false;}

function runRoot(pin){
  var c=ctx(),f=c.focused;
  switch(pin){
    case 'changeSession':return P.openSwitcher();
    case 'renameWorkspace':return c.session&&openRename('session',c.session.id,true);
    case 'renameTab':return c.tab&&openRename('tab',c.tab.id,true);
    case 'newSession':return P.newSessionNow();
    case 'newLocalSession':return newSessionOn(null);
    case 'newSessionOnHost':case 'addRemoteHost':case 'editRemoteHost':case 'manageRemoteHosts':return openPage({id:pin},true);
    case 'newTab':return P.newTabNow();
    case 'goToDirectory':return openGoToDirectory(true);
    case 'insertPath':return openInsertPath(true);
    case 'previousTab':case 'nextTab':return P.cycleTab(pin==='nextTab'?1:-1);
    case 'moveTabLeft':case 'moveTabRight':{var j=P.tabMoveIndex(c.tab,c.session,pin==='moveTabLeft'?-1:1);if(j>=0)P.moveTab({action:'moveTab',tab:c.tab.id,index:j});return;}
    case 'moveTabTo':return openPage({id:'moveTab',tab:c.tab.id},true);
    case 'closeTab':return P.closeTabAsk(c.tab);
    case 'closeOtherTabs':return c.tab&&P.closeTarget({action:'closeOtherTabs',tab:c.tab.id},T('Did you mean to close the other tabs?'));
    case 'previousSession':case 'nextSession':return P.cycleSession(pin==='nextSession'?1:-1);
    case 'refreshSessions':return P.refresh();
    case 'collapseOtherSessions':return P.collapseOthers();
    case 'closeSession':return c.session&&P.closeSessionAsk(c.session);
    case 'toggleFullScreen':return FS.toggle();
    case 'splitLeft':return P.splitPane(f,'left');
    case 'splitColumns':return P.splitPane(f,'right');
    case 'splitUp':return P.splitPane(f,'up');
    case 'splitRows':return P.splitPane(f,'down');
    case 'splitBestFit':return P.splitBestFit();
    case 'zoomPane':return P.toggleZoomPane(f);
    case 'floatPane':return FLT.toggle(f);
    case 'minimizeFloating':return FLT.minimizeToggle();
    case 'minimizeAllFloating':return FLT.minimizeAll();
    case 'newFloatingPane':return FLT.newFloating(f);
    case 'movePaneToNewTab':return movePaneTo(f,null);
    case 'movePaneToTab':return openPage({id:'paneTab',pane:f},true);
    case 'jumpToPreviousPrompt':case 'jumpToNextPrompt':return jumpToPrompt(pin==='jumpToNextPrompt'?1:-1);
    case 'agentRelay':return openPage({id:'relay',pane:f},true);
    case 'toggleActivitySounds':return PR.set({playSounds:!toggleOn(pin,c)});
    case 'changeShortcut':return openPage({id:'shortcuts'},true);
    case 'previousPane':case 'nextPane':return P.focusCycle(pin==='nextPane'?1:-1);
    case 'balanceSplits':return P.balanceSplits();
    case 'closePane':return P.closePaneAsk(f);
    case 'closeOtherPanes':return P.closeOtherPanes(f);
    case 'find':return P.openFind(f);
    case 'copyPaneID':return P.copyText(f);
    case 'clearTerminal':return P.withTerm(f,function(t){t.clear();});
    case 'resetTerminal':return P.resetTerminal(f);
    case 'copyFromPane':return P.withTerm(f,function(t){if(t.hasSelection())P.copyText(t.getSelection());});
    case 'pasteIntoPane':return P.withTerm(f,function(t){
      if(navigator.clipboard&&navigator.clipboard.readText)navigator.clipboard.readText().then(function(s){if(s)t.paste(s);}).catch(function(e){P.log('pal:paste',e);});});
    case 'selectAllInPane':return P.withTerm(f,function(t){t.selectAll();});
    case 'renamePane':return openRename('pane',f,true);
    case 'scrollFocusedPageUp':return P.withTerm(f,function(t){t.scrollPages(-1);});
    case 'scrollFocusedPageDown':return P.withTerm(f,function(t){t.scrollPages(1);});
    case 'subpage.theme':return openPage({id:'theme'},true);
    case 'subpage.cursorStyle':return openPage({id:'cursorStyle'},true);
    case 'paneStyle.comfortable':case 'paneStyle.compact':return PR.set({paneStyle:pin.slice(10)});
    case 'tabStyle.above':case 'tabStyle.left':case 'tabStyle.right':return PR.set({tabStyle:pin.slice(9)});
    case 'toggleSplitHeaders':return PR.set({paneHeaders:!toggleOn(pin,c)});
    case 'toggleActivityInTabs':return PR.set({activityInTabs:!toggleOn(pin,c)});
    case 'toggleSystemNotifications':return P.setNotifyEnabled(!P.notifyEnabled());
    case 'toggleSidebar':return P.toggleSidebar();
    case 'activity':return P.toggleActivity();
    case 'showActivityBySession':return P.showSidebarActivity('session');
    case 'showActivityByPriority':return P.showSidebarActivity('priority');
    case 'filterSidebar':return P.focusFilter();
    case 'colorScheme.auto':case 'colorScheme.light':case 'colorScheme.dark':return PR.set({colorScheme:pin.slice(12)});
    case 'copyWebShellTabLink':return P.copyWebShellLink(f);
    case 'gridMode':return P.gridToggle();
    case 'subpage.interfaceStyle':return openPage({id:'interfaceStyle'},true);
    case 'subpage.optionKey':return openPage({id:'optionKey'},true);
    case 'copyWebShellURL':return P.webShellURL(function(url){P.copyText(url);});
    case 'openWebShellInBrowser':return P.webShellURL(function(url){window.open(url,'_blank','noopener');});
  }
  // Turning Terminal Notifications on asks the browser for permission (the app asks macOS when
  // its notifications are first turned on); a refusal leaves the setting on, as in the app.
  if(pin==='toggleTerminalNotifications'&&!toggleOn(pin,c)&&Notification.permission==='default'){try{Notification.requestPermission();}catch(_e){}}
  if(LOOK_TOGGLES[pin]){var o={};o[LOOK_TOGGLES[pin]]=!toggleOn(pin,c);return PR.set(o);}
  if(pin.indexOf('choice.')===0)return openPage({id:'choice',choice:pin.slice(7)},true);
  if(pin.indexOf('focusPaneDirection.')===0)return P.focusDirection(['left','right','up','down'][+pin.slice(-1)]);
  if(pin.indexOf('movePaneDirection.')===0){var to=P.paneNeighbour(['left','right','up','down'][+pin.slice(-1)]);if(to)P.movePane(f,to);return;}
  if(pin.indexOf('status.')===0)return openPage({id:'status',state:pin.slice(7)},true);
}

// Rows: {id, t (title, translated unless v), sub, d (detail), sec, ck, cv (chevron), stay, run, comp, icon, pin, kw}
function rootRows(){
  var c=ctx(),q=st.query,trimmed=q.trim(),cur={};
  cur['paneStyle.'+(c.prefs.paneStyle||'comfortable')]=1;cur['tabStyle.'+P.tabStyle()]=1;cur['colorScheme.'+(c.prefs.colorScheme||'auto')]=1;
  var specs=[];
  ROOT.forEach(function(spec,i){
    var pin=spec[0];if(!rootWhen(pin,c))return;
    var title=Array.isArray(spec[1])?spec[1][toggleOn(pin,c)?1:0]:spec[1];
    var kw=localizedKeywords(title,keywordsFor(pin));
    if(trimmed&&score(T(title),kw,q)==null)return;
    var keys=KEYS.label(pin,spec[2]),value=keys?null:mainValue(pin,c);
    specs.push({id:pin,t:title,d:value!=null?value:keys,sec:spec[3]||null,stay:!!spec[4],ck:!!cur[pin],pin:pin,kw:kw,
      cv:(!!spec[4]&&pin!=='manageRemoteHosts')||pin==='changeSession',run:(function(p){return function(){runRoot(p);};})(pin)});
  });
  var rows;
  if(!trimmed){
    var seen={};
    rows=specs.map(function(r){var s=r.sec;r.sec=s&&!seen[s]?(seen[s]=1,s):null;return r;});
  }else{
    var order=ranked(specs,function(r){return T(r.t);},function(r){return r.kw;},q),groups=[];
    order.forEach(function(r){var g=r.sec||'Commands',found=null;groups.forEach(function(x){if(x.t===g)found=x;});if(found)found.items.push(r);else groups.push({t:g,items:[r]});});
    rows=[];groups.forEach(function(g){g.items.forEach(function(r,i){r.sec=i===0?g.t:null;rows.push(r);});});
    rows=rows.concat(switchRows(c,trimmed));
  }
  return rows;
}
// For a query: the sessions and tabs it names (CommandPaletteView's sessionMatches/tabMatches).
function switchRows(c,q){
  var needle=q.toLowerCase(),out=[],sessions=sessionsOf(c),tabsOut=[];
  sessions.forEach(function(s){
    if(s.name.toLowerCase().indexOf(needle)<0)return;
    var isCur=c.session&&s.id===c.session.id;
    out.push({id:'switch-session-'+s.id,t:s.name,v:1,d:isCur?'Current Session':'Switch Session',sub:s.tabs.length+' tab'+(s.tabs.length===1?'':'s'),
      run:function(){P.switchSession(s);}});
  });
  if(out.length)out[0].sec='Sessions';
  sessions.forEach(function(s){
    var isCur=c.session&&s.id===c.session.id;
    s.tabs.forEach(function(t,i){
      var target=P.tabTarget(t),pane=t.panes.filter(function(p){return p.id===target;})[0]||t.panes[0]||{};
      var title=t.title||pane.title||'Terminal',path=P.displayPath(pane.path||'');
      if(title.toLowerCase().indexOf(needle)<0&&path.toLowerCase().indexOf(needle)<0)return;
      var n=i<8?i+1:(i===s.tabs.length-1?9:0);
      var parts=[];if(sessions.length>1)parts.push(s.name);if(path)parts.push(path);
      tabsOut.push({id:'switch-tab-'+t.id,t:title,v:1,d:isCur?(n?'⌘'+n:'Switch Tab'):s.name,dv:!isCur,sub:parts.join(' · ')||null,subv:1,
        run:function(){P.open(P.tabTarget(t));}});
    });
  });
  if(tabsOut.length)tabsOut[0].sec='Tabs';
  return out.concat(tabsOut);
}

// ── Pages ──
var CURSORS=['block','bar','underline'],BLINKS=[['off',0],['fast',250],['normal',500],['slow',750]];
function themesFor(dark){
  var lead=dark?'merino-dark':'merino-light';
  var coll=typeof Intl!=='undefined'&&Intl.Collator?new Intl.Collator(undefined,{numeric:true,sensitivity:'base'}):null;
  return PR.themes().filter(function(t){return t.a===(dark?'d':'l');}).sort(function(a,b){
    if((a.id===lead)!==(b.id===lead))return a.id===lead?-1:1;
    return coll?coll.compare(a.n,b.n):(a.n<b.n?-1:a.n>b.n?1:0);
  });
}
function matches(label){var q=st.query.trim().toLowerCase();return !q||label.toLowerCase().indexOf(q)>=0;}
function choiceRows(id){
  var p=PR.get(),rows=[];
  function opt(label,selected,apply,detail,verbatim){rows.push({id:'subpage-'+id+'-'+rows.length,t:label,v:verbatim,ck:selected,d:detail||'',run:apply});}
  switch(id){
    case 'terminalFont':
      P.fontFamilies(p.fontFamily).forEach(function(f){if(matches(f))opt(f,f===p.fontFamily,function(){PR.set({fontFamily:f});},'',true);});
      break;
    case 'blinkInterval':
      BLINKS.forEach(function(b){var label=cap(b[0]);if(matches(label))opt(label,(p.cursorBlink||'normal')===b[0],function(){PR.set({cursorBlink:b[0]});},b[1]+' ms');});
      break;
    case 'language':
      [['system',T('System')],['en','English'],['zh-Hans','简体中文']].forEach(function(l){if(matches(l[1]))opt(l[1],(p.language||'system')===l[0],function(){PR.set({language:l[0]});},'',true);});
      break;
    case 'animationStyle':
      ['snappy','natural','off'].forEach(function(a){if(matches(cap(a)))opt(cap(a),(p.animation||'snappy')===a,function(){PR.set({animation:a});});});
      break;
    case 'lightTheme':case 'darkTheme':{
      var dark=id==='darkTheme',curId=P.themeId(dark);
      themesFor(dark).forEach(function(t){if(matches(t.n)){var o={};o[dark?'darkTheme':'lightTheme']=t.id;opt(t.n,t.id===curId,function(){PR.set(o);},'',true);}});
      break;
    }
    // 0–5 icons above the panes, 0–3 in a sidebar.
    case 'tabIconCount':{
      var n=lookPref(p,'tabIconCount');
      for(var k=0;k<=(P.isSideStyle()?3:5);k++)(function(k){if(matches(String(k)))opt(String(k),k===n,function(){PR.set({tabIconCount:k});},'',true);})(k);
      break;
    }
    default:
      if(LOOK_CHOICES[id]){
        var lc=LOOK_CHOICES[id],cur=lookPref(p,lc[0]);
        lc[1].forEach(function(o){if(matches(T(o[1]))){var ch={};ch[lc[0]]=o[0];opt(o[1],o[0]===cur,function(){PR.set(ch);});}});
      }
  }
  var q=st.query.trim();
  if(q&&VALUE_IDS.indexOf(id)>=0){
    var v=parseValue(id,q);
    if(v)rows.push({id:'subpage-'+id+'-value',t:'Set '+CHIPS[id]+' to '+formatValue(v),v:1,d:'↩',run:function(){applyValue(id,v);}});
  }
  return rows;
}
function applyValue(id,v){
  switch(id){
    case 'fontSize':return PR.set({fontSize:v.n});
    case 'characterSpacing':return PR.set({charSpacing:v.n,charSpacingUnit:v.u==='%'?'%':'px'});
    case 'lineHeight':return PR.set({lineHeight:v.n});
    case 'horizontalPadding':return PR.set({paddingX:v.n});
    case 'verticalPadding':return PR.set({paddingY:v.n});
    case 'blinkInterval':{
      var preset=BLINKS.filter(function(b){return b[1]===v.n&&b[1]>0;})[0];
      var ch={cursorBlink:v.n===0?'off':preset?preset[0]:'custom'};if(v.n>0)ch.blinkMs=v.n;
      return PR.set(ch);
    }
  }
}
function statusRows(state){
  var rows=[[ 'Enable status','enabled'],['Show activity in tabs','tabs'],['Show system notifications','notifications'],['Count in browser tab title','badge'],['Play sound','sound']];
  var out=rows.filter(function(r){return matches(r[0]);}).map(function(r){
    var on=r[1]==='sound'?soundOn(state):statusOn(state,r[1]);
    return {id:'status-'+state+'-'+r[1],t:r[0],d:on?'On':'Off',stay:true,cv:false,run:function(){var o={};o['status.'+state+'.'+r[1]]=!on;PR.set(o);}};
  });
  // The app's Sound row while Play sound is on: its page lists the seven sounds.
  if(soundOn(state)&&matches('Sound'))out.push({id:'status-'+state+'-sound-page',t:'Sound',d:cap(soundOf(state)),stay:true,run:function(){openNested({id:'sound',state:state,parent:{id:'status',state:state,back:'status-'+state+'-sound-page'}});}});
  return out;
}
function moveTabRows(tabId){
  var c=ctx(),f=P.findTab(tabId);if(!f)return [];
  var rows=[];
  sessionsOf(c).forEach(function(s){
    if(s.id===f.session.id||!matches(s.name))return;
    rows.push({id:'move-tab-'+s.id,t:s.name,v:1,sec:'This Window',run:function(){P.moveTab({action:'moveTab',tab:tabId,session:s.id});}});
  });
  if(f.session.tabs.length>1&&matches('New Session'))rows.push({id:'move-tab-new-session',t:'New Session',sec:'New',run:function(){P.moveTab({action:'moveTab',tab:tabId,newSession:true});}});
  return rows;
}
function renameRows(page){
  var draft=st.query.trim(),valid=draft.length<=128&&!/[\u0000-\u001f\u007f-\u009f]/.test(st.query.trim());
  if(page.kind==='session'){
    if(!draft||!valid)return [];
    return [{id:'rename-session',t:'Rename Session to “'+draft+'”',v:1,d:'↩',run:function(){submitRename(page,draft);}}];
  }
  if(page.kind==='tab'){
    if(!valid)return [];
    return [{id:'rename-tab',t:draft?'Rename to “'+draft+'”':'Restore Default Title',v:!!draft,d:'↩',run:function(){submitRename(page,draft);}}];
  }
  if(!valid||!P.locateId(page.target))return [];
  return [{id:'rename-pane',t:draft?'Rename to “'+draft+'”':'Restore Default Title',v:!!draft,d:'↩',run:function(){submitRename(page,draft);}}];
}
function submitRename(page,name){
  var body={action:page.kind==='tab'?'renameTab':page.kind==='session'?'renameSession':'renamePane',name:name};
  body[page.kind]=page.target;
  P.api('POST',body).then(function(){return P.refresh();}).catch(P.fail);
}
function dirRows(){
  var d=st.dirs,sid=st.page&&st.page.session;if(!d||d.query!==st.query)return [];
  return d.entries.filter(function(e){return e.dir;}).map(function(e){return {id:'directory-'+e.path,t:e.name,v:1,sec:'Go to',icon:'folder',comp:e.input,run:function(){P.newTabAt(e.path,sid);}};});
}
function livePane(id){var m=id&&P.paneMeta(id);return !!m&&typeof m.exited!=='number';}
function dirPage(){return !!st.page&&(st.page.id==='goToDirectory'||st.page.id==='insertPath');}
// Insert Path (TerminalPathBrowser): the focused pane's folders and files from its server (a
// remote host's too; an older host's server lists folders only); ⏎ types the chosen path at the cursor, escaped for the shell
// as LocalPathCatalog.escaped does, and Tab completes it.
function escapedPath(p){
  if(!p||/[\u0000-\u001f\u007f-\u009f]/.test(p))return null;
  return Array.from(p).map(function(c,i){
    var home=i===0&&c==='~'&&(p==='~'||p.indexOf('~/')===0);
    return ' \\"\'`$&;|<>()[]{}*!?#^~'.indexOf(c)>=0&&!home?'\\'+c:c;}).join('');
}
function pathRows(pg){
  var d=st.dirs;if(!d||d.query!==st.query)return [];
  return d.entries.map(function(e){return {id:'path-'+e.path,t:e.name,v:1,icon:e.dir?'folder':'doc',comp:e.input,run:function(){
    var text=escapedPath(e.input),t=P.term(pg.pane);if(text&&t){try{t.paste(text);}catch(x){P.log('pal:insert',x);}}P.focusActivePaneTerm();}};});
}
function openInsertPath(fromRoot){
  var id=P.focusedPaneId();if(!livePane(id))return;
  if(st.open&&st.page&&st.page.id==='insertPath'){close(true);return;}
  if(fromRoot&&st.open)openPage({id:'insertPath',pane:id},true);else open({id:'insertPath',pane:id});
}
// Go to Directory: LocalPathCatalog.entries on the server's folders (nav listDirs).
function loadDirs(){
  var q=st.query,seq=++st.dirSeq;
  var slash=q.lastIndexOf('/'),dirInput=slash>=0?q.slice(0,slash+1):'',prefix=slash>=0?q.slice(slash+1):q;
  var useHome=q.charAt(0)!=='/';
  var pane=st.page&&st.page.pane||P.focusedPaneId(),at=P.locateId(pane),base=(at&&at.pane&&at.pane.path)||'~';
  if(/[\u0000-\u001f\u007f-\u009f]/.test(q)){st.dirs={query:q,entries:[]};render();return;}
  var path=q==='~'?'~':q===''?base:(dirInput===''?base:(dirInput.charAt(0)==='/'||dirInput.charAt(0)==='~'?dirInput:base.replace(/\/$/,'')+'/'+dirInput));
  if(q==='~')prefix='';
  // A remote host's pane lists that host's folders (the server asks the host).
  P.api('POST',{action:'listDirs',pane:pane,path:path,prefix:q==='~'?'':prefix}).then(function(j){
    if(seq!==st.dirSeq||st.query!==q)return;
    var home=j.home||'',dir=j.path||path,entries=[];
    function abbreviated(p){return home&&home!=='/'&&(p===home||p.indexOf(home+'/')===0)?'~'+p.slice(home.length):p;}
    function cand(p,name,file){return {path:p,dir:!file,name:name||p.split('/').filter(Boolean).pop()||'/',input:(useHome?abbreviated(p):p)+(p==='/'||file?'':'/')};}
    if(j.exists&&j.is_dir){
      if(q==='~'){entries.push(cand(dir));}
      else{
        if(q!==''&&prefix==='')entries.push(cand(dir));
        (j.dirs||[]).forEach(function(n){entries.push(cand(dir==='/'?'/'+n:dir+'/'+n,n));});
        if(st.page&&st.page.id==='insertPath')(j.files||[]).forEach(function(n){entries.push(cand(dir==='/'?'/'+n:dir+'/'+n,n,true));});
      }
    }
    st.dirs={query:q,entries:entries};
    render();
  }).catch(function(e){if(seq===st.dirSeq){st.dirs={query:q,entries:[]};render();}P.log('pal:dirs',e);});
}

// Page description: chip, placeholder, rows, empty message (CommandPaletteView's liveEmptyMessage).
function pageInfo(){
  var pg=st.page,rec=KEYS.recording();
  if(rec)return {chip:null,ph:'Press shortcut for “'+T(rec.title)+'”…',phv:0,rows:recordingRows(),empty:rec.msg||'Press any shortcut key combination, or Esc to cancel',back:true,
    hint:T('Type a new keybinding for “%@” — press Esc to cancel.').replace('%@',T(rec.title))};
  if(!pg){
    return {chip:null,ph:'Search commands, sessions, and tabs…',rows:rootRows(),empty:'No Results',foot:true,hl:true};
  }
  switch(pg.id){
    case 'theme':{
      var dark=PR.isDark(),curId=P.themeId(dark);
      return {chip:'Theme',ph:'Select Theme…',empty:'No matching options',rows:themesFor(dark).filter(function(t){return matches(t.n);}).map(function(t){
        var o={};o[dark?'darkTheme':'lightTheme']=t.id;
        return {id:'subpage-theme-'+t.id,t:t.n,v:1,ck:t.id===curId,run:function(){PR.set(o);}};})};
    }
    case 'cursorStyle':{
      var cs=PR.get().cursorStyle||'block';
      return {chip:'Cursor Style',ph:'Select Cursor Style…',empty:'No matching options',rows:CURSORS.filter(function(x){return matches(cap(x));}).map(function(x){
        return {id:'subpage-cursor-'+x,t:cap(x),ck:cs===x,run:function(){PR.set({cursorStyle:x});}};})};
    }
    case 'choice':{
      var id=pg.choice,vt=VALUE_TEXT[id],q=st.query.trim();
      var empty=vt?(q?vt[2]:vt[1]):'No matching options';
      return {chip:CHIPS[id],ph:vt?vt[0]:LOOK_PH[id]||(id==='lightTheme'||id==='darkTheme'?'Select Theme…':'Select '+CHIPS[id]+'…'),rows:choiceRows(id),empty:empty};
    }
    case 'interfaceStyle':case 'optionKey':{
      var isUi=pg.id==='interfaceStyle',key=isUi?'interfaceStyle':'optionKey',cv=lookPref(PR.get(),key);
      return {chip:isUi?'Interface Style':'Option Key Behavior',ph:isUi?'Select Interface Style…':'Select Option Key Behavior…',empty:'No matching options',
        rows:(isUi?INTERFACE_STYLES:OPTION_KEYS).filter(function(o){return matches(T(o[1]));}).map(function(o){
          var ch={};ch[key]=o[0];return {id:'subpage-'+key+'-'+o[0],t:o[1],ck:cv===o[0],run:function(){PR.set(ch);}};})};
    }
    case 'status':{
      var chip=cap(pg.state)+' Status';
      return {chip:chip,ph:'Search '+chip+'…',rows:statusRows(pg.state),empty:'No matching options',phArgs:true};
    }
    case 'moveTab':return {chip:'Move Tab to',ph:'Move tab to…',rows:moveTabRows(pg.tab),empty:'No matching options'};
    case 'paneTab':return {chip:null,ph:'Move pane to tab…',empty:'No matching tabs',rows:paneDestinations().filter(function(d){return matches(d.title);}).map(function(d){
      return {id:d.tab.id,t:d.title,v:1,d:'↩',run:function(){movePaneTo(pg.pane,d.tab.id);}};})};
    case 'relay':return {chip:'Relay to Agent',ph:'Add handoff note or filter agents…',rows:relayRows(pg),empty:'No matching options'};
    case 'shortcuts':return {chip:'Change Shortcut',ph:'Search actions…',rows:shortcutRows(),empty:'No matching options'};
    case 'sound':{
      var cur=soundOf(pg.state);
      return {chip:'Sound',ph:'Select Sound…',empty:'No matching options',rows:SOUND_NAMES.filter(function(n){return matches(cap(n));}).map(function(n){
        return {id:'status-'+pg.state+'-sound-'+n,t:cap(n),ck:n===cur,stay:true,cv:false,run:function(){var o={};o['status.'+pg.state+'.soundChoice']=n;PR.set(o);SND.play(n);openNested(pg.parent);}};})};
    }
    case 'goToDirectory':return {chip:'Go to Directory',ph:'Path…',rows:dirRows(),empty:'No matching folders'};
    case 'insertPath':{
      var ip=P.locateId(pg.pane),cwd=(ip&&ip.pane&&ip.pane.path)||'';
      return {chip:'Insert Path',ph:cwd?P.displayPath(cwd).replace(/\/$/,'')+(cwd==='/'?'':'/'):'Path…',phv:1,rows:pathRows(pg),
        empty:st.dirs&&st.dirs.query===st.query?'No matching paths':'Loading paths…',note:'↑↓ navigate · ⇥ complete · ⏎ insert'};
    }
    case 'newSessionOnHost':case 'addRemoteHost':case 'editRemoteHost':case 'manageRemoteHosts':case 'host':return hostPageInfo(pg);
    case 'rename':{
      if(pg.kind==='session')return {chip:'Rename Session',ph:pg.current,phv:1,rows:renameRows(pg),empty:st.query.trim()?'Use a single-line session name (max 128 characters)':'Type a new session name'};
      if(pg.kind==='tab')return {chip:'Rename Tab',ph:pg.current,phv:1,rows:renameRows(pg),empty:'Use a single-line tab name'};
      return {chip:'Rename Pane',ph:pg.current,phv:1,rows:renameRows(pg),empty:'Use a single-line pane name (max 128 characters)'};
    }
  }
  return {chip:null,ph:'',rows:[],empty:'No Results'};
}
// A chip or placeholder that names a page: "Working Status" is the app's "Working" + " Status".
function chipText(s){return T(s);}

// ── Drawing ──
function render(){
  if(st.phone){phPageRender();return;}
  if(!root)return;
  syncCap();
  var info=pageInfo();
  st.rows=headingOnce(info.rows);st.empty=info.empty;st.hl=!!info.hl;
  if(st.sel>=st.rows.length||st.sel<0)st.sel=0;
  while(st.rows[st.sel]&&st.rows[st.sel].off&&st.sel<st.rows.length-1)st.sel++;
  chipEl.style.display=info.chip?'':'none';iconEl.style.display=info.chip||info.back?'none':'';backEl.style.display=info.back&&!info.chip?'':'none';
  hintEl.style.display=info.hint?'':'none';if(info.hint)hintEl.lastChild.textContent=info.hint;
  noteEl.style.display=info.note?'':'none';if(info.note)noteEl.textContent=T(info.note);
  if(info.chip)chipEl.textContent=info.chipv?info.chip:chipText(info.chip);
  var ph=info.phv?info.ph:T(info.ph);
  if(input.placeholder!==ph)input.placeholder=ph;
  divEl.style.display=footEl.style.display=info.foot?'':'none';
  drawRows();
}
var capFor='';
function syncCap(){
  var sec=getComputedStyle(document.documentElement).getPropertyValue('--wt-sec').trim();
  if(sec===capFor)return;capFor=sec;
  var m=/^#([0-9a-f]{6})$/i.exec(sec);
  if(m){var n=parseInt(m[1],16);root.style.setProperty('--pal-cap','rgba('+(n>>16)+','+(n>>8&255)+','+(n&255)+',.35)');}
}
function headingOnce(rows){var prev=null;return rows.map(function(r){if(!r.sec){prev=null;return r;}if(r.sec===prev){r=Object.assign({},r);r.sec=null;}else prev=r.sec;return r;});}
function titleNode(r){
  var text=r.v?r.t:T(r.t),span=el('span','pal-t');
  var ranges=st.hl&&!st.page?highlights(text,st.query):[];
  if(!ranges.length){span.textContent=text;return span;}
  var at=0;
  ranges.forEach(function(g){if(g[0]>at)span.appendChild(document.createTextNode(text.slice(at,g[0])));span.appendChild(el('b',null,text.slice(g[0],g[1])));at=g[1];});
  if(at<text.length)span.appendChild(document.createTextNode(text.slice(at)));
  return span;
}
function drawRows(){
  rowsEl.textContent='';
  var frag=document.createDocumentFragment();
  st.rows.forEach(function(r,i){
    if(r.sec){var h=el('div','pal-sec'+(i===0?' first':''),T(r.sec));frag.appendChild(h);}
    var row=el('div','pal-row'+(i===st.sel?' sel':'')+(r.off?' off':'')+(r.kept?' kept':''));row.setAttribute('data-i',i);row.setAttribute('role','option');
    if(r.off)row.setAttribute('aria-disabled','true');
    if(r.tip)row.title=T(r.tip);
    if(r.icon&&SVG[r.icon])row.insertAdjacentHTML('beforeend',SVG[r.icon]);
    var tt=el('div','pal-tt');tt.appendChild(titleNode(r));
    if(r.sub)tt.appendChild(el('div','pal-sub',r.subv?r.sub:T(r.sub)));
    row.appendChild(tt);row.appendChild(el('span','pal-gap'));
    if(r.d)row.appendChild(el('span','pal-d',r.dv?r.d:T(r.d)));
    if(r.ck)row.insertAdjacentHTML('beforeend',SVG.check);
    if(r.cv!=null?r.cv:r.stay)row.insertAdjacentHTML('beforeend',SVG.chev);
    frag.appendChild(row);
  });
  if(!st.rows.length)frag.appendChild(el('div','pal-empty',T(st.empty)));
  rowsEl.appendChild(frag);
  rowsEl.classList.toggle('lazy',st.rows.length>40);
  sizeList();
  scrollSel();
}
// min(content, 426, max(100, viewport − 175)), as the app sizes its list.
function sizeList(){
  var vh=window.innerHeight||800;
  listEl.style.height=Math.min(rowsEl.offsetHeight,426,Math.max(100,vh-175))+'px';
}
function paintSel(){
  var rows=rowsEl.querySelectorAll('.pal-row');
  for(var i=0;i<rows.length;i++)rows[i].classList.toggle('sel',i===st.sel);
  scrollSel();
}
function scrollSel(){
  var row=rowsEl.querySelector('.pal-row.sel');if(!row)return;
  var prev=row.previousElementSibling,top=prev&&prev.classList.contains('pal-sec')?prev.offsetTop:row.offsetTop,bottom=row.offsetTop+row.offsetHeight;
  if(top<listEl.scrollTop)listEl.scrollTop=top-4;
  else if(bottom>listEl.scrollTop+listEl.clientHeight)listEl.scrollTop=bottom-listEl.clientHeight+4;
}

// ── Keys: ↑/↓ wrap, ↩ runs, Tab completes, Esc steps back (Workspace.cancelPalette) ──
function onKey(e){
  e.stopPropagation();
  if(e.isComposing||e.keyCode===229)return;
  var n=st.rows.length;
  if(e.key==='ArrowDown'||e.key==='ArrowUp'||(e.ctrlKey&&(e.key==='n'||e.key==='p'))){
    e.preventDefault();if(!n){st.sel=0;return;}
    var d=(e.key==='ArrowDown'||e.key==='n')?1:-1,at=st.sel;
    for(var k=0;k<n;k++){at=((at+d)%n+n)%n;if(!st.rows[at].off)break;}
    st.sel=at;paintSel();return;
  }
  if(e.key==='Enter'){e.preventDefault();
    // ⌘↩ records a shortcut for the selected command (the app's palette `alternate`).
    if(e.metaKey){var row=st.rows[st.sel];if(row&&!st.page&&row.pin&&KEYS.titles[row.pin])beginRecording(row.pin,row.t);return;}
    if(n)activate(st.sel);return;}
  if(e.key==='Tab'){e.preventDefault();var r=st.rows[st.sel];if(r&&r.comp){setQuery(r.comp);st.sel=0;}return;}
  if(e.key==='Escape'){e.preventDefault();cancel();return;}
  if(e.shiftKey&&e.metaKey&&(e.key==='p'||e.key==='P')){e.preventDefault();close(true);}
  // ⌃⌘I again closes Insert Path (the app's path browser toggles).
  if(e.ctrlKey&&e.metaKey&&e.code==='KeyI'&&st.page&&st.page.id==='insertPath'){e.preventDefault();close(true);}
}
function cancel(){
  if(KEYS.recording()){var r=KEYS.recording();if(r.conflict){r.conflict=null;r.msg='';render();}else finishRecording();return;}
  if(st.query||input.value){setQuery('');return;}
  // A page with a parent (Sound under its status page) goes back to it (PaletteSubpage.parent).
  if(st.page&&st.page.parent){openNested(st.page.parent);return;}
  if(st.page){
    var ret=st.ret;st.page=null;st.ret=null;
    if(ret){setQuery(ret.query);st.sel=ret.sel;render();focusInput();}
    else close(true);
    return;
  }
  close(true);
}
function activate(i){
  var r=st.rows[i];if(!r||r.off||!st.open)return;
  var keep=r.stay||(st.page&&(st.page.id==='status'||st.page.id==='shortcuts'))||KEYS.recording();
  if(keep){r.run();if(st.open)render();return;}
  close(false);
  setTimeout(function(){try{r.run();}catch(e){P.log('pal:run',e);}},0);
}
function setQuery(q,typed){
  st.query=q;if(input.value!==q){input.value=q;try{input.setSelectionRange(q.length,q.length);input.scrollLeft=input.scrollWidth;}catch(_e){}}
  st.sel=0;
  if(dirPage()){loadDirs();}
  if(st.page&&st.page.id==='addRemoteHost')adding.error=null;
  render();
  listEl.scrollTop=0;
  if(!typed)focusInput();
}
function focusInput(){try{input.focus({preventScroll:true});}catch(_e){input.focus();}}

// ── Open and close (opacity and scale 0.98 -> 1 over 0.15 s, ease-out) ──
function open(page,query){
  if(!P.isDesktopDocked())return page?phPage(page,query):false;
  ensureDom();
  P.dkCloseFloating('palette');
  clearTimeout(st.closing);
  root.style.visibility='';
  document.body.classList.toggle('dk-still',P.motionOff());
  st.page=page||null;st.ret=null;st.query='';st.sel=0;st.dirs=null;
  input.value='';
  if(!st.open){st.open=true;void root.offsetWidth;root.classList.add('open');scrim.classList.add('show');}
  if(query!=null){st.query=query;input.value=query;}
  setTimeout(function(){try{input.setSelectionRange(input.value.length,input.value.length);input.scrollLeft=input.scrollWidth;}catch(_e){}},0);
  if(dirPage())loadDirs();
  if(st.page&&HOST_PAGES[st.page.id]){adding.error=null;loadHosts();}
  render();
  selectChecked();
  focusInput();
  return true;
}
function openPage(page,fromRoot,query){
  if(!st.open)return open(page,query);
  if(st.phone){
    pgStack.push({page:st.page,query:st.query});st.page=page;st.query=query||'';pg.input.value=st.query;st.dirs=null;
    if(page.id==='goToDirectory')loadDirs();
    if(HOST_PAGES[page.id]){adding.error=null;loadHosts();}
    render();pg.list.scrollTop=0;return;
  }
  st.ret=fromRoot?{query:st.query,sel:st.sel}:null;
  st.page=page;st.query=query||'';input.value=st.query;st.sel=0;st.dirs=null;
  setTimeout(function(){try{input.setSelectionRange(input.value.length,input.value.length);input.scrollLeft=input.scrollWidth;}catch(_e){}},0);
  if(dirPage())loadDirs();
  if(HOST_PAGES[page.id]){adding.error=null;loadHosts();}
  render();selectChecked();focusInput();
}
// A page opened from another page (openNestedPaletteSubpage): Escape later returns to what was
// there before the first page, not to the page in between; `back` names the row to select.
function openNested(page){
  if(!st.open)return open(page);
  st.page=page;st.query='';input.value='';st.sel=0;st.dirs=null;
  if(HOST_PAGES[page.id]){adding.error=null;loadHosts();}
  render();
  for(var i=0;page.back&&i<st.rows.length;i++){if(st.rows[i].id===page.back){st.sel=i;paintSel();break;}}
  focusInput();
}
// The app opens a page on its current value.
function selectChecked(){if(!st.page)return;for(var i=0;i<st.rows.length;i++){if(st.rows[i].ck){st.sel=i;paintSel();return;}}}
function close(focusTerm){
  if(!st.open)return;
  if(st.phone){st.phone=false;st.open=false;st.page=null;KEYS.end();pg.root.classList.remove('show');pg.input.blur();return;}
  st.open=false;KEYS.end();
  root.classList.remove('open');scrim.classList.remove('show');
  input.blur();
  clearTimeout(st.closing);
  st.closing=setTimeout(function(){if(!st.open){root.style.visibility='hidden';st.page=null;st.ret=null;}},P.motionOff()?0:200);
  if(focusTerm!==false)P.focusActivePaneTerm();
}
function toggle(){if(st.open)close(true);else open(null);}
function openRename(kind,id,fromRoot){
  var current='';
  if(kind==='session'){var s=P.findSession(id);if(!s)return;current=s.name;}
  else if(kind==='tab'){var f=P.findTab(id);if(!f)return;current=f.tab.title;}
  else{var at=P.locateId(id);if(!at)return;current=[at.pane.title,P.displayPath(at.pane.path||'')].filter(Boolean).join(' ');}
  var page={id:'rename',kind:kind,target:id,current:current};
  if(fromRoot&&st.open)openPage(page,true);else open(page);
}
function openGoToDirectory(fromRoot){
  var at=P.locateId(P.focusedPaneId());if(!at||!livePane(at.pane.id))return;
  var dir=at.pane.path||'/',seed=dir==='/'?'/':dir.replace(/\/+$/,'')+'/';
  if(st.open&&st.page&&st.page.id==='goToDirectory'){setQuery(seed);return;}
  if(fromRoot&&st.open)openPage({id:'goToDirectory'},true,seed);else open({id:'goToDirectory'},seed);
}
// ── Remote hosts (RemoteHostManager, WorkspaceView's host sections, CommandPaletteView's host pages) ──
// The browser reaches the hosts through this Mac's server (nav `remoteHosts`, `addRemoteHost`,
// `updateRemoteHost`, `removeRemoteHost`, `reconnectHost`, `disconnectHost`, `newSession {host}`);
// no token ever comes back to the page. The page draws its sidebar's host parts with these.
var HOST_BADGE={ssh:'SSH',http:'HTTP',https:'HTTPS',unixSocket:'Socket'};
// Why a host is not connected, as the server says it (English, `remote_web.rs`, `remote_ssh.rs`): the
// app's own words, with what `%@` stands for, and those only the web has (HOST_REASONS).
var HOST_SAID=['Not connected to fugue-server','Connection lost','Failed to launch fugue-server: %@','Timed out reaching %@ over SSH',
  'Timed out opening SSH tunnel to %@','Could not reach fugue-server on %@','SSH tunnel exited before connecting',
  'fugue-server started but socket did not appear','fugue-server not found on remote host (install at ~/.local/bin/fugue-server)',
  // HostConnectFailure (Swift), HOST_* (remote_web.rs).
  'Connection refused','Connection timed out','Host name not found','The network cannot reach this host','The token is missing or wrong',
  'The relay cannot reach this host','No Fugue Server at this address','Secure connection failed'];
var HOST_REASONS={'The request timed out.':'请求超时。','SSH hosts connect from the Fugue app.':'SSH 主机请在 Fugue App 中连接。',
  '%@ is not installed on that host':'那台主机上没有安装 %@','the host\'s Fugue Server is older':'那台主机上的 Fugue Server 版本过旧',
  'The Fugue server on %@ is too old for %@ from the web. Update Fugue there.':'%@ 上的 Fugue Server 版本过旧，网页上不能这样操作。请在那台机器上更新 Fugue。',
  'Permission denied (os error %@)':'没有权限','Read-only file system (os error %@)':'文件系统是只读的','No space left on device (os error %@)':'磁盘空间不足'};
// `text` in the page's language: a table's own entry, or one of its patterns filled in; null when
// no table has it.
function saidIn(text){
  if(HOST_REASONS[text])return HOST_REASONS[text];
  if(T(text)!==text)return T(text);
  var all=HOST_SAID.concat(Object.keys(HOST_REASONS));
  for(var i=0;i<all.length;i++){
    if(all[i].indexOf('%@')<0)continue;
    var m=new RegExp('^'+all[i].split('%@').map(function(p){return p.replace(/[.*+?^${}()|[\]\\]/g,'\\$&');}).join('([\\s\\S]+)')+'$').exec(text);if(!m)continue;
    var n=0;
    return (HOST_REASONS[all[i]]||T(all[i])).replace(/%@/g,function(){n++;return i===2?hostT(m[n]):m[n];});
  }
  return null;
}
function hostT(s){return core.zh&&s&&saidIn(s)||T(s);}
// ── Why a request failed, in words. Everything on the page that says so asks here (G._wbWhy). ──
// The server answers with a code (`NavOutcome::failure`), at times with a text that says more: a
// host's refusal (`key`), or the system's error (`detail`). These are the codes the page itself has
// no words for (MESSAGES, index.html); WebPaletteParityTests checks that none is missing.
var FAIL_SAID={
  origin:['The server does not take requests from this address','服务器不接受来自这个网址的请求'],
  size:['It is too large','内容太大'],request:['The server did not understand it; reload the page','服务器无法处理这个请求，请刷新网页'],
  action:['The server cannot do this; reload the page','服务器不支持这个操作，请刷新网页'],
  cwd:['The folder does not exist','文件夹不存在'],
  held:['The folder does not answer. The computer’s screen may show a question whether Fugue may read it: allow it there, then try again','文件夹没有回应。电脑屏幕上可能有一个是否允许 Fugue 读取它的询问：在那里点「允许」，再重试'],
  path:['The path cannot be read','无法读取这个路径'],name:['The name is not valid','名称无效'],
  zoom:['There is only one pane','只有一个窗格'],float:['The pane cannot float','这个窗格不能浮动'],dock:['The pane cannot dock','这个窗格不能停靠'],
  unavailable:['This server does not offer it','这个服务器没有提供这项功能'],write:['The file cannot be written','无法写入文件'],save:['It could not be saved','无法保存'],invalid:['The setting was not accepted','设置没有被接受'],
  binary:['It is not a text file','不是文本文件'],image:['The image is gone','图片已不存在'],
  transcript:['The conversation cannot be read','无法读取这段对话'],tool:['The step is no longer in the conversation','这一步已不在对话记录里'],
  changed:['The screen of the terminal has changed','终端里的画面已经变了'],keys:['It can only be chosen in the terminal','只能在终端里选择'],
  input:['The terminal’s input box could not be cleared','没能清空终端的输入框'],unsent:['The terminal did not take it','终端没有接收'],
  answered:['It was already answered in the terminal','已经在终端里回答过了'],question:['The terminal is not on this question','终端里当前不是这个问题'],
  queue:['It is no longer in the terminal’s queue','它已不在终端的排队里'],unread:['It is too long to be read from the terminal','内容太长，没能从终端里完整读出来'],
  first:['Another message goes before this one','前面还有一条排队消息'],busy:['The agent is working','智能体正在工作'],mode:['The terminal did not switch','终端没有切换过去'],
  unsupported:['This agent cannot do it','这个智能体不支持'],agent:['The agent is not installed','没有安装这个智能体'],
  remote:['It does not work on a remote host','远端主机上不能这样操作'],catalog:['The list of models cannot be read','无法读取模型列表'],
  app_server:['The agent did not accept it','智能体没有接受'],todos:['The to-dos cannot be read','无法读取待办'],feishu:['Feishu did not accept it','飞书没有接受'],
  offline:['The host is not connected','主机未连接'],link:['The server cannot be reached; the message is still in the composer','连不上服务器，内容还在输入框里'],timeout:['It took too long','等待超时'],unreachable:['The host cannot be reached','连不上这台主机'],
  auth:['The host refused the sign-in','主机拒绝了登录'],ssh:['The SSH connection failed','SSH 连接失败'],address:['The address is not valid','地址无效'],
  duplicate:['That remote host is already saved.','该远程主机已保存。'],
  relay:['This relay has no preview port','这个转发服务器没有预览端口'],scheme:['Only http and https addresses can be shown','只能显示 http 和 https 地址'],
  host:['Only addresses of the tab’s computer and its local network can be shown','只能显示标签页所在电脑和它局域网里的地址'],port:['This port belongs to Fugue','这是 Fugue 自己的端口']};
// Codes whose text names only an id, or says the same.
var FAIL_ENOUGH=/^(gone|request|offline|link|timeout|duplicate|invalid)$/;
// `own`: a caller's words for a code that means something else there, by code.
function why(e,own){
  var code=String(e&&e.message||''),text=e&&(e.key||e.detail),mine=FAIL_SAID[code];
  var words=own&&own[code]||(P.messages||{})[code]||(mine?mine[core.zh?1:0]:'');
  if(typeof text==='string'&&text&&code!=='confirm'){
    if(!core.zh)return words&&!/\s/.test(text)?words:text;
    var known=saidIn(text);if(known)return known;
    return words?(FAIL_ENOUGH.test(code)?words:words+'（'+text+'）'):text;
  }
  if(words)return words;
  var http=/^HTTP (\d+)$/.exec(code);
  if(http)return core.zh?'服务器返回了错误 '+http[1]:'The server answered '+http[1];
  if(/failed to fetch|load failed|networkerror|network connection|timed out|aborted/i.test(code))return core.zh?'连不上服务器':'The server cannot be reached';
  return code||(core.zh?'未知错误':'Unknown error');
}
G._wbWhy=why;
function treeHosts(){var t=P.tree();return t&&t.hosts||[];}
// The hosts with their addresses (nav remoteHosts); the tree's list until it comes.
var hostList=null,hostSeq=0;
function loadHosts(){
  var seq=++hostSeq;
  return P.api('POST',{action:'remoteHosts'}).then(function(j){if(seq===hostSeq){hostList=j.hosts||[];if(st.open)render();}return hostList;})
    .catch(function(e){P.log('hosts:list',e);return hostList||treeHosts();});
}
function hostsNow(){var byId={};(hostList||[]).forEach(function(h){byId[h.id]=h;});return treeHosts().map(function(h){return Object.assign({},byId[h.id]||{},h);});}
// RemoteHostConnectionState.statusText.
function hostStatus(h){
  if(h.state==='connecting')return T('Connecting…');
  if(h.state==='connected')return T('Connected');
  if(h.state==='reconnecting')return T('Reconnecting')+' ('+(h.attempt||1)+')…';
  return h.reason?hostT(h.reason):T('Disconnected');
}
function hostBadge(h){return h.relay_tunnel_id?T('Relay'):HOST_BADGE[h.kind]||'';}
function hostAct(body){P.act(body);}
function hostMenuItems(h,header){
  var name=h?h.name:T('This Mac'),items=[];
  if(header)items.push({label:T('New Session on')+' '+name,run:function(){newSessionOn(h);}});
  if(!h)return items;
  var edit={label:T('Edit Host…'),run:function(){hostDialog(h);}},again={label:T('Reconnect'),run:function(){hostAct({action:'reconnectHost',id:h.id});}};
  var remove={label:T('Remove Host'),run:function(){hostAct({action:'removeRemoteHost',id:h.id});}};
  if(header)return items.concat([edit,'-',again,{label:T('Disconnect Host'),run:function(){hostAct({action:'disconnectHost',id:h.id});}},remove]);
  return [again,edit,'-',remove];
}
function newSessionOn(h){if(h)hostAct({action:'newSession',host:h.id});else hostAct({action:'newSession',host:'local',launch:P.shellLaunchId()});}
// The address the Add Remote Host page and dialog take (ParsedRemoteHostAddress.parse).
var ADDRESS_ERRORS={empty:'Enter a server’s address, an ssh:// login, or a socket path.',space:'Host address cannot contain spaces.',
  url:'Enter an HTTP or HTTPS URL, an ssh:// address, a bare hostname and port, or an absolute socket path.',
  ssh:'Enter a valid SSH address, such as ssh://user@host.',socket:'Enter an absolute Unix socket path, such as /tmp/fugue/server.sock.'};
function hostChar(c){return /[A-Za-z0-9\-._~%!$&'()*+,;=\[\]:]/.test(c)||c.charCodeAt(0)>127;}
function splitUrl(rest){
  rest=rest.split('#')[0];
  var q=rest.indexOf('?'),before=q>=0?rest.slice(0,q):rest,query=q>=0?rest.slice(q+1):null;
  var slash=before.indexOf('/'),auth=slash>=0?before.slice(0,slash):before,path=slash>=0?before.slice(slash):'';
  var at=auth.lastIndexOf('@'),user=at>=0?auth.slice(0,at).split(':')[0]:null,hp=at>=0?auth.slice(at+1):auth,host,port=null;
  if(hp.charAt(0)==='['){var end=hp.indexOf(']');if(end<0)return null;host=hp.slice(0,end+1);var after=hp.slice(end+1);if(after.charAt(0)===':')port=after.slice(1);else if(after)return null;}
  else{var c=hp.lastIndexOf(':');host=c>=0?hp.slice(0,c):hp;port=c>=0?hp.slice(c+1):null;}
  if(!host||!Array.from(host).every(hostChar))return null;
  if(port){if(!/^\d+$/.test(port)||+port>65535)return null;}else port=null;
  if(user!=null&&!Array.from(user).every(hostChar))return null;
  return {user:user,host:host,port:port,path:path,query:query};
}
function parseAddress(raw){
  var t=String(raw||'').trim();
  if(!t)return {err:ADDRESS_ERRORS.empty};
  if(/\s/.test(t))return {err:ADDRESS_ERRORS.space};
  if(t.charAt(0)==='/'||t.indexOf('~/')===0){
    var segs=t.split('/').filter(Boolean);if(!segs.length)return {err:ADDRESS_ERRORS.socket};
    var last=segs[segs.length-1],parent=segs.length>1?segs[segs.length-2]:'';
    return {kind:'unixSocket',normalized:t,display:last==='server.sock'&&parent?parent:last};
  }
  var lower=t.toLowerCase(),m=/^(https?|wss?):\/\//.exec(lower);
  if(m){
    var u=splitUrl(t.slice(m[0].length));if(!u)return {err:ADDRESS_ERRORS.url};
    var secure=m[1]==='https'||m[1]==='wss',port=u.port?':'+u.port:'',segs2=u.path.split('/').filter(Boolean),ti=segs2.indexOf('t'),tunnel=ti>=0?segs2[ti+1]:null;
    if(tunnel&&!(/^[A-Za-z0-9_-]{8,64}$/.test(tunnel)))tunnel=null;
    var prefix=tunnel?'/'+segs2.slice(0,ti+2).join('/'):'';
    var token=null;(u.query||'').split('&').forEach(function(p){var kv=p.split('=');if(token==null&&decodeURIComponent(kv[0])==='token')token=decodeURIComponent(kv.slice(1).join('='));});
    return {kind:secure?'https':'http',normalized:(secure?'https':'http')+'://'+u.host+port+prefix,display:tunnel||u.host+port,token:token,relay:!!tunnel};
  }
  if(lower.indexOf('ssh://')===0||t.indexOf('@')>=0){
    var s=splitUrl(lower.indexOf('ssh://')===0?t.slice(6):t);if(!s)return {err:ADDRESS_ERRORS.ssh};
    return {kind:'ssh',normalized:'ssh://'+(s.user?s.user+'@':'')+s.host+(s.port?':'+s.port:''),display:s.host};
  }
  var colon=t.lastIndexOf(':');
  if(colon>0&&t.indexOf('://')<0&&/^\d+$/.test(t.slice(colon+1))&&+t.slice(colon+1)>=1&&+t.slice(colon+1)<=65535){
    var b=splitUrl(t);if(b)return {kind:'http',normalized:'http://'+b.host+':'+t.slice(colon+1),display:b.host+':'+t.slice(colon+1)};
  }
  return {err:'“%@” is not an HTTP, HTTPS, or ssh:// address or an absolute socket path',arg:t};
}
function addressError(p){return T(p.err).replace('%@',p.arg||'');}
// After a host action that opens a terminal: the page shows it.
function openAnswer(j){P.refresh().then(function(){if(j&&j.pane)P.open(j.pane);});}
// The palette's pages.
var adding={busy:false,error:null};
function hostPageRows(pg){
  var q=st.query.trim(),ql=q.toLowerCase(),hosts=hostsNow();
  function has(list){return !ql||list.some(function(x){return String(x||'').toLowerCase().indexOf(ql)>=0;});}
  if(pg.id==='newSessionOnHost'){
    var rows=[];
    if(has([T('This Mac'),'This Mac','local','mac','本机']))rows.push({id:'new-session-host-local',t:'This Mac',sub:'Create a session on This Mac',run:function(){newSessionOn(null);}});
    hosts.forEach(function(h){
      if(!has([h.name,h.address,HOST_BADGE[h.kind],'remote','远程']))return;
      var online=h.state==='connected',addr=h.address?' · '+h.address:'';
      rows.push({id:'new-session-host-'+h.id,t:h.name,v:1,d:online?'●':'',dv:1,sub:(online?T('Connected'):T('Offline · Reconnect & create session'))+addr,subv:1,run:function(){newSessionOn(h);}});
    });
    if(has([T('Add Remote Host…'),'Add Remote Host','add','new','添加']))rows.push({id:'new-session-host-add',t:'Add Remote Host…',sec:'New',stay:true,icon:'globePlus',run:function(){openNested({id:'addRemoteHost'});}});
    return rows;
  }
  if(pg.id==='addRemoteHost'){
    if(!q)return [];
    var p=parseAddress(q);if(p.err)return [];
    return [{id:'add-remote-host-submit',t:adding.busy?T('Connecting…'):T('Add Remote Host')+' “'+q+'”',v:1,d:adding.busy?'':'↩',dv:1,
      sub:adding.error||((p.relay?T('Relay'):HOST_BADGE[p.kind])+' · '+p.normalized),subv:1,stay:true,cv:false,icon:'globePlus',run:function(){submitAdd(q);}}];
  }
  if(pg.id==='editRemoteHost'){
    return hosts.filter(function(h){return has([h.name,h.address]);}).map(function(h){
      return {id:'edit-remote-host-'+h.id,t:h.name,v:1,sub:h.address||'',subv:1,run:function(){hostDialog(h);}};});
  }
  if(pg.id==='manageRemoteHosts'){
    var out=hosts.filter(function(h){return has([h.name,h.address]);}).map(function(h){
      return {id:'manage-host-'+h.id,t:h.name,v:1,d:hostBadge(h),dv:1,sub:[h.address,hostStatus(h)].filter(Boolean).join(' · '),subv:1,stay:true,
        run:function(){openNested({id:'host',host:h.id,parent:{id:'manageRemoteHosts',back:'manage-host-'+h.id}});}};});
    if(has([T('Add Remote Host…'),'add']))out.push({id:'manage-host-add',t:'Add Remote Host…',sec:'New',run:function(){hostDialog(null);}});
    return out;
  }
  if(pg.id==='host'){
    var h=hosts.filter(function(x){return x.id===pg.host;})[0];if(!h)return [];
    var online=h.state==='connected',acts=online
      ?[['New Session',function(){newSessionOn(h);}],['Disconnect Host',function(){hostAct({action:'disconnectHost',id:h.id});}]]
      :[['Reconnect',function(){hostAct({action:'reconnectHost',id:h.id});}]];
    acts=acts.concat([['Edit Host…',function(){hostDialog(h);}],['Remove Host',function(){hostAct({action:'removeRemoteHost',id:h.id});}]]);
    return acts.filter(function(a){return has([T(a[0])]);}).map(function(a,i){return {id:'host-'+h.id+'-'+i,t:a[0],sub:i===0?[hostBadge(h),h.address,hostStatus(h)].filter(Boolean).join(' · '):null,subv:1,run:a[1]};});
  }
  return [];
}
function hostPageInfo(pg){
  var rows=hostPageRows(pg),q=st.query.trim();
  if(pg.id==='newSessionOnHost')return {chip:'New Session on Host',ph:'Choose a host',rows:rows,empty:'No matching options'};
  if(pg.id==='addRemoteHost'){var p=q?parseAddress(q):null;return {chip:'Add Remote Host',ph:'ssh://me@host, https://host, /sock',phv:1,rows:rows,empty:p&&p.err?addressError(p):'Type the address, ssh:// login, or socket path'};}
  if(pg.id==='editRemoteHost')return {chip:'Edit Remote Host',ph:'Choose a host',rows:rows,empty:treeHosts().length?'No matching options':'No remote hosts configured'};
  if(pg.id==='manageRemoteHosts')return {chip:'Remote Hosts',ph:'Choose a host',rows:rows,empty:treeHosts().length?'No matching options':'No remote hosts configured'};
  var h=hostsNow().filter(function(x){return x.id===pg.host;})[0];
  return {chip:h?h.name:'Remote Host',chipv:!!h,ph:'',rows:rows,empty:'No matching options'};
}
// Add Remote Host: connected first, saved once it answers, and its first session opens.
function submitAdd(q){
  if(adding.busy)return;
  adding.busy=true;adding.error=null;render();
  P.api('POST',{action:'addRemoteHost',address:q}).then(function(j){
    adding.busy=false;loadHosts();
    if(st.open&&st.page&&st.page.id==='addRemoteHost')close(false);
    openAnswer(j);
  }).catch(function(e){adding.busy=false;adding.error=why(e);render();});
}
// Add / Edit Remote Host (the app's sheet, RemoteHostsPage's editor): no QR import in a browser;
// a pasted pairing link gives its token instead.
var dlg=null;
function hostDialog(h,again){
  ensureHostCss();
  // The editor needs the host's address (nav remoteHosts): the tree names hosts only.
  if(h&&!h.address){
    var full=(hostList||[]).filter(function(x){return x.id===h.id;})[0];
    if(full)h=Object.assign({},full,h);
    else if(!again){loadHosts().then(function(){hostDialog(h,true);});return;}
  }
  if(dlg)dlg.close();
  var editing=!!h,box=el('div','hd-card'),scrimEl=el('div','hd-scrim');
  box.setAttribute('role','dialog');
  box.appendChild(el('div','hd-title',T(editing?'Edit Remote Host':'Add Remote Host')));
  box.appendChild(el('div','hd-subtitle',T(editing?'Changes are saved locally on this Mac.':'Fugue connects to the address and saves it on this Mac.')));
  function field(label,value,ph,secret){
    var wrap=el('label','hd-field'),head=el('span','hd-label');head.appendChild(el('span',null,T(label)));
    var badge=el('span','hd-badge');head.appendChild(badge);wrap.appendChild(head);
    var input=el('input');input.type=secret?'password':'text';input.spellcheck=false;input.autocomplete='off';input.value=value||'';input.placeholder=ph||'';
    wrap.appendChild(input);box.appendChild(wrap);return {input:input,badge:badge};
  }
  var name,address,token;
  if(editing)name=field('Host Name',h.name,'Display name in sidebar');
  address=field('Host Address',editing?h.address:'','ssh://me@host, https://host, /sock');
  token=field('Access Token','',editing&&h.has_token?'Saved; type to replace':"The server's token, from its pairing link or QR code",true);
  if(!editing)name=field('Name (Optional)','','Display name in sidebar');
  var error=el('div','hd-error');error.hidden=true;box.appendChild(error);
  var buttons=el('div','hd-buttons'),cancel=el('button','hd-btn',T('Cancel')),ok=el('button','hd-btn primary',T(editing?'Save':'Connect'));
  cancel.type=ok.type='button';buttons.appendChild(cancel);buttons.appendChild(ok);box.appendChild(buttons);
  function sync(){
    var p=parseAddress(address.input.value),web=p.kind==='http'||p.kind==='https';
    address.badge.textContent=p.err?'':(p.relay?T('Relay'):HOST_BADGE[p.kind]);
    token.input.parentNode.style.display=p.kind&&!web?'none':'';
    token.badge.textContent=!editing&&web&&!p.token&&!token.input.value?T('Required'):'';
    if(!editing)name.input.placeholder=p.display||'Display name in sidebar';
  }
  // A pasted link (…/mobile?token=…): the token goes to its field, the address loses it.
  function takeToken(){
    var p=parseAddress(address.input.value);
    if(p.token&&(p.kind==='http'||p.kind==='https')){token.input.value=p.token;address.input.value=p.normalized;}
  }
  address.input.addEventListener('input',function(e){if(e.inputType&&e.inputType.indexOf('Paste')>=0)takeToken();error.hidden=true;sync();});
  token.input.addEventListener('input',sync);
  function finish(){if(dlg&&dlg.box===box)dlg.close();}
  function submit(){
    takeToken();
    var p=parseAddress(address.input.value);
    if(p.err){error.textContent=addressError(p);error.hidden=false;return;}
    if(editing&&!name.input.value.trim()){error.textContent=T('Enter a host name.');error.hidden=false;return;}
    var body=editing?{action:'updateRemoteHost',id:h.id,name:name.input.value.trim(),address:address.input.value.trim()}
      :{action:'addRemoteHost',address:address.input.value.trim(),name:name.input.value.trim()};
    if(token.input.value.trim())body.token=token.input.value.trim();
    ok.disabled=cancel.disabled=true;ok.textContent=T(editing?'Save':'Connect')+'…';error.hidden=true;
    P.api('POST',body).then(function(j){finish();loadHosts();if(editing)P.refresh();else openAnswer(j);})
      .catch(function(e){ok.disabled=cancel.disabled=false;ok.textContent=T(editing?'Save':'Connect');
        var msg=why(e);
        error.textContent=msg;error.hidden=false;});
  }
  cancel.onclick=finish;ok.onclick=submit;scrimEl.onclick=finish;
  box.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Escape'){e.preventDefault();finish();}else if(e.key==='Enter'&&!ok.disabled){e.preventDefault();submit();}});
  document.body.appendChild(scrimEl);document.body.appendChild(box);
  dlg={box:box,close:function(){box.remove();scrimEl.remove();dlg=null;P.focusActivePaneTerm();}};
  sync();
  setTimeout(function(){(editing?name:address).input.focus();},0);
}
// The sidebar's host parts (WorkspaceView: SidebarHostHeaderView, DisconnectedHostRowView).
var HOST_SVG={laptop:'<svg viewBox="0 0 13 13" aria-hidden="true" data-icon="laptopcomputer"><rect x="2" y="2.6" width="9" height="6.4" rx="1"/><path d="M.6 10.6h11.8"/></svg>',
  globe:'<svg viewBox="0 0 14 12" aria-hidden="true" data-icon="globe"><circle cx="7" cy="6" r="5"/><path d="M2 6h10M7 1c1.6 1.4 2.4 3.1 2.4 5S8.6 9.6 7 11C5.4 9.6 4.6 7.9 4.6 6S5.4 2.4 7 1"/></svg>',
  chev:'<svg viewBox="0 0 9 9" aria-hidden="true"><path d="M3 1l3.3 3.5L3 8"/></svg>',
  stack:'<svg viewBox="0 0 17 16" aria-hidden="true" data-icon="rectangle.stack.badge.plus"><path d="M7 1.5h6.4M5.6 3.8h9.2"/><path d="M5 9.2V7.6A1.6 1.6 0 0 1 6.6 6h7.8A1.6 1.6 0 0 1 16 7.6v5.4a1.6 1.6 0 0 1-1.6 1.6H8.6"/><circle class="ring" cx="3.8" cy="12.2" r="4.1"/><circle class="fill" cx="3.8" cy="12.2" r="3.4"/><path class="knock" d="M3.8 10.5v3.4M2.1 12.2h3.4"/></svg>',
  globePlus:'<svg viewBox="0 0 16 16" aria-hidden="true" data-icon="custom.globe.badge.plus"><circle cx="9.2" cy="6.8" r="6.1"/><ellipse cx="9.2" cy="6.8" rx="2.6" ry="6.1"/><path d="M3.1 6.8h12.2M4.1 3.6h10.2M4.1 10h10.2"/><circle class="ring" cx="4" cy="12" r="4.1"/><circle class="fill" cx="4" cy="12" r="3.4"/><path class="knock" d="M4 10.3v3.4M2.3 12h3.4"/></svg>',
  again:'<svg viewBox="0 0 11 12" aria-hidden="true"><path d="M9.6 6.6A4.1 4.1 0 1 1 8.4 3.3"/><path d="M8.9.9l-.4 2.6-2.6-.4"/></svg>'};
function hostHead(h,title,cls){
  var hd=el('div','nav-host-head'+(h?' remote':'')+(cls||''));hd.innerHTML=h?HOST_SVG.globe:HOST_SVG.laptop;
  hd.appendChild(el('span','nav-host-title',title));return hd;
}
function hostSection(h,has,panel){
  ensureHostCss();
  var key='host:'+(h?h.id:'local'),c=P.collapsed(),folded=has&&!!c[key],title=h?h.name:T('This Mac');
  var box=el('div','nav-host-section'+(folded?' folded':'')),hd=hostHead(h,title);
  box.setAttribute('data-host',h?h.id:'local');
  if(has)hd.insertAdjacentHTML('beforeend','<span class="nav-host-chev">'+HOST_SVG.chev+'</span>');
  var b=el('button','nav-host-new');b.type='button';b.innerHTML=HOST_SVG.stack;b.title=T('New Session on')+' '+title;b.setAttribute('aria-label',b.title);
  b.onclick=function(e){e.stopPropagation();newSessionOn(h);};hd.appendChild(b);
  hd.onclick=function(){if(!has)return;var cc=P.collapsed();if(cc[key])delete cc[key];else cc[key]=1;P.collapsed([]);};
  hd.oncontextmenu=function(e){e.preventDefault();e.stopPropagation();P.menu(hostMenuItems(h,true),e.clientX,e.clientY);};
  box.appendChild(hd);panel.appendChild(box);return box;
}
function hostRow(h){
  ensureHostCss();
  var row=el('div','nav-host-row'+(h.state==='reconnecting'||h.state==='connecting'?' again':''));row.setAttribute('data-host',h.id);row.title=h.name;
  row.appendChild(el('span','nav-host-dot'));
  var text=el('span','nav-host-text');text.appendChild(el('span','nav-host-name',h.name));text.appendChild(el('span','nav-host-state',hostStatus(h)));row.appendChild(text);
  var again=el('button','nav-host-reconnect');again.type='button';again.innerHTML=HOST_SVG.again;again.title=T('Reconnect');again.setAttribute('aria-label',again.title);
  again.onclick=function(e){e.stopPropagation();hostAct({action:'reconnectHost',id:h.id});};row.appendChild(again);
  row.oncontextmenu=function(e){e.preventDefault();e.stopPropagation();P.menu(hostMenuItems(h,false),e.clientX,e.clientY);};
  return row;
}
// The footer's New Session with hosts: the app's 214 pt "New Session on Host" popover.
var pop=null;
function closePop(){if(pop){pop.remove();pop=null;document.removeEventListener('mousedown',popAway,true);document.removeEventListener('keydown',popKey,true);}}
function popAway(e){if(pop&&!pop.contains(e.target))closePop();}
function popKey(e){if(e.key==='Escape'){e.stopPropagation();closePop();}}
function hostPopover(btn){
  ensureHostCss();
  if(pop){closePop();return;}
  pop=el('div','hp-pop');pop.appendChild(el('div','hp-head',T('New Session on Host')));
  function item(icon,title,trail,run,off){
    var r=el('div','hp-row'+(off?' off':''));r.innerHTML=icon;r.appendChild(el('span','hp-t',title));
    if(trail)r.appendChild(trail);
    r.onclick=function(){closePop();run();};pop.appendChild(r);
  }
  item(HOST_SVG.laptop,T('This Mac'),null,function(){newSessionOn(null);});
  treeHosts().forEach(function(h){var on=h.state==='connected';item(HOST_SVG.globe,h.name,on?el('span','hp-dot'):el('span','hp-sub',T('Offline')),function(){newSessionOn(h);},!on);});
  pop.appendChild(el('div','hp-sep'));
  item(HOST_SVG.globePlus,T('Add Remote Host…'),null,function(){open({id:'addRemoteHost'});});
  document.body.appendChild(pop);
  var r=btn.getBoundingClientRect(),w=214,left=Math.max(8,Math.min(window.innerWidth-w-8,r.left+r.width/2-w/2));
  // An NSPopover above the button: its arrow points at the button's centre, 13 pt above it.
  pop.style.left=left+'px';pop.style.top=Math.max(8,r.top-pop.offsetHeight-13)+'px';pop.style.setProperty('--hp-arrow',(r.left+r.width/2-left)+'px');
  setTimeout(function(){document.addEventListener('mousedown',popAway,true);document.addEventListener('keydown',popKey,true);},0);
}
var hostCssDone=false;
function ensureHostCss(){
  if(hostCssDone)return;hostCssDone=true;
  var style=el('style');style.id='host-style';style.textContent=[
  '.nav-host-head{cursor:default}',
  '.nav-host-head.remote>svg{color:var(--wt-accent);opacity:.9}',
  '.nav-host-title{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
  '.nav-host-chev{display:inline-flex;opacity:0;transform:rotate(90deg);transition:transform .15s,opacity .12s}',
  '.nav-host-head .nav-host-chev svg{width:9px;height:9px;flex:0 0 9px;color:var(--wt-ter);stroke-width:1.7}',
  '.nav-host-head:hover .nav-host-chev,.folded>.nav-host-head .nav-host-chev{opacity:1}',
  '.folded>.nav-host-head .nav-host-chev{transform:none}',
  '.nav-host-new{display:inline-flex;align-items:center;justify-content:center;margin-left:auto;width:22px;height:22px;padding:0;border:0;background:none;color:rgb(var(--wt-fg-rgb));opacity:0;pointer-events:none}',
  '.nav-host-head:hover .nav-host-new{opacity:1;pointer-events:auto}',
  '.nav-host-head .nav-host-new svg{width:15px;height:14px;flex:0 0 15px;color:inherit}',
  '.nav-host-head .nav-host-new svg .ring,.hp-row svg .ring{fill:var(--hp-k,var(--wt-win));stroke:none}',
  '.nav-host-head .nav-host-new svg .fill,.hp-row svg .fill{fill:currentColor;stroke:none}',
  '.nav-host-head .nav-host-new svg .knock,.hp-row svg .knock{stroke:var(--hp-k,var(--wt-win));stroke-width:1.3}',
  '.nav-host-section.folded>.nav-session-group{display:none}',
  '.nav-host-row.again .nav-host-dot{background:#ff9500}',
  '.nav-host-row.again .nav-host-state{color:#ff9500}',
  '.hp-pop{position:fixed;z-index:330;width:214px;box-sizing:border-box;padding:5px;border-radius:12px;color:var(--wt-fg);font:13px/1.2 var(--dk-font);',
  '  background:rgba(var(--hp-mat),.78);-webkit-backdrop-filter:blur(30px) saturate(1.6);backdrop-filter:blur(30px) saturate(1.6);--hp-mat:236,236,238;',
  '  box-shadow:inset 0 0 0 1px rgba(255,255,255,.5),0 10px 26px rgba(0,0,0,.2)}',
  'html[data-appearance="dark"] .hp-pop{--hp-mat:44,44,46;box-shadow:inset 0 0 0 1px rgba(255,255,255,.14),0 10px 26px rgba(0,0,0,.3)}',
  '.hp-pop::after{content:"";position:absolute;left:var(--hp-arrow,50%);bottom:-8px;width:16px;height:8px;margin-left:-8px;background:rgba(var(--hp-mat),.78);clip-path:polygon(0 0,100% 0,50% 100%)}',
  '.hp-head{font:600 11px/14px var(--dk-font);color:var(--wt-ter);padding:4px 10px 5px}',
  '.hp-row{--hp-k:rgb(var(--hp-mat));display:flex;align-items:center;gap:8px;height:28px;padding:0 8px;border-radius:6px;cursor:default}',
  '.hp-row:hover{--hp-k:var(--wt-accent);background:var(--wt-accent);color:var(--wt-accent-fg)}',
  '.hp-row svg{width:15px;height:14px;flex:0 0 15px;color:var(--wt-sec)}',
  '.hp-row.off svg{color:var(--wt-ter)}.hp-row.off .hp-t{opacity:.65}',
  '.hp-row:hover svg{color:inherit}',
  '.hp-dot{flex:0 0 6px;width:6px;height:6px;margin-left:auto;border-radius:50%;background:#34c759}',
  '.hp-row:hover .hp-dot{background:currentColor}',
  '.hp-row svg *,.hd-card svg *{fill:none;stroke:currentColor;stroke-width:1.2;stroke-linecap:round;stroke-linejoin:round}',
  '.hp-t{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
  '.hp-sub{margin-left:auto;padding-left:4px;font-size:10.5px;color:var(--wt-ter)}',
  '.hp-row:hover .hp-sub{color:inherit;opacity:.85}',
  '.hp-sep{height:1px;margin:4px 8px;background:rgba(var(--wt-fg-rgb),.1);opacity:.6}',
  '.hd-scrim{position:fixed;inset:0;z-index:340;background:rgba(0,0,0,.18)}',
  '.hd-card{position:fixed;z-index:341;top:12vh;left:calc(50% - 220px);width:440px;box-sizing:border-box;padding:20px;border-radius:12px;color:var(--wt-fg);',
  '  font:13px/1.3 var(--dk-font);background:var(--wt-win,#fff);box-shadow:inset 0 0 0 1px rgba(var(--wt-fg-rgb),.1),0 18px 40px rgba(0,0,0,.28)}',
  '.hd-title{font:600 15px/20px var(--dk-font)}',
  '.hd-subtitle{font-size:11px;color:var(--wt-sec);margin:2px 0 14px}',
  '.hd-field{display:flex;flex-direction:column;gap:5px;margin-bottom:12px}',
  '.hd-label{display:flex;align-items:center;gap:6px;font:500 11px/14px var(--dk-font);color:var(--wt-sec)}',
  '.hd-badge:not(:empty){font:600 9px/1 var(--dk-font);padding:2px 5px;border-radius:4px;background:rgba(var(--wt-fg-rgb),.08);color:var(--wt-sec)}',
  '.hd-field input{height:26px;padding:0 8px;border-radius:6px;border:1px solid rgba(var(--wt-fg-rgb),.16);background:rgba(var(--wt-fg-rgb),.04);color:var(--wt-fg);font:13px var(--dk-font);outline:none}',
  '.hd-field input:focus{border-color:var(--wt-accent);box-shadow:0 0 0 3px var(--wt-accent-ring,rgba(0,122,255,.25))}',
  '.hd-field input::placeholder{color:var(--wt-ter)}',
  '.hd-error{margin:-2px 0 12px;padding:8px 10px;border-radius:6px;background:rgba(255,59,48,.1);color:#ff3b30;font-size:12px}',
  '.hd-buttons{display:flex;justify-content:flex-end;gap:8px}',
  '.hd-btn{height:24px;padding:0 14px;border-radius:6px;border:0;font:13px var(--dk-font);background:rgba(var(--wt-fg-rgb),.08);color:var(--wt-fg)}',
  '.hd-btn.primary{background:var(--wt-accent);color:var(--wt-accent-fg)}',
  '.hd-btn:disabled{opacity:.5}',
  // On a phone the editor is a card across the screen, over the settings panel, with touch-size fields.
  '@media (max-width:899px),(pointer:coarse){',
  '  .hd-scrim{z-index:430;background:rgba(0,0,0,.42)}',
  '  .hd-card{z-index:431;left:12px;right:12px;width:auto;top:calc(env(safe-area-inset-top) + 48px);max-height:calc(100% - 60px);overflow-y:auto;font-size:15px}',
  '  .hd-title{font-size:17px}.hd-subtitle{font-size:12px}.hd-label{font-size:12px}',
  '  .hd-field input{height:40px;font-size:16px;border-radius:9px}',
  '  .hd-btn{flex:1;height:44px;font-size:16px;border-radius:10px}',
  '}'
  ].join('\n');
  document.head.appendChild(style);
}
var HOST_PAGES={newSessionOnHost:1,addRemoteHost:1,editRemoteHost:1,manageRemoteHosts:1,host:1};
G._wbHosts={
  t:T,status:hostStatus,
  sections:function(hosts,boxes,panel){
    var t=P.tree(),ss=t&&t.sessions||[];
    var local=hostSection(null,ss.some(function(s){return !s.host;}),panel);
    hosts.forEach(function(h){var has=ss.some(function(s){return s.host===h.id;});if(has||h.state==='connected')boxes[h.id]=hostSection(h,has,panel);});
    return local;
  },
  rows:function(hosts,boxes,panel){hosts.forEach(function(h){if(!boxes[h.id]&&h.state!=='connected')panel.appendChild(hostRow(h));});},
  // The phone's list: a host's head, and why it is not connected; what a tap on the head does (true:
  // done; else the page folds the host).
  rowsOf:function(h,shut,n){
    var out=[G._wbHostRows.head({h:h,host:h&&h.id,sessions:n},shut)];
    if(h&&h.state&&h.state!=='connected'&&!shut)out.push(G._wbHostRows.off(h,function(){hostAct({action:'reconnectHost',id:h.id});}));
    return out;
  },
  tap:function(id,act){
    var h=treeHosts().filter(function(x){return x.id===id;})[0]||null;
    if(act==='hostnew')newSessionOn(h);
    else if(act)G._wbPhone.menu(h?h.name:T('This Mac'),hostMenuItems(h,true));
    else if(h&&h.state&&h.state!=='connected'&&h.state!=='connecting')hostAct({action:'reconnectHost',id:h.id});
    else return false;
    return true;
  },
  popover:hostPopover,add:function(){open({id:'addRemoteHost'});},page:function(name){open({id:name});},edit:hostDialog,parse:parseAddress
};
window.addEventListener('resize',function(){if(st.open)sizeList();});
PR.onChange(function(){if(st.open)render();});

// ── History Matches (TerminalHistorySearchPanel): the find bar's panel for what xterm's lines do
// not hold. The server searches the pane's scrollback above the page's lines and, while the pane
// shows its alternate screen or the page finds nothing, its coding agent's transcript (nav
// searchHistory; a remote pane's host does it). Rows are the app's: the match (two lines, four
// and its neighbours when selected), a copy button, newest first; ↩ / ⇧↩ walk into them after the
// page's own matches, as the app's moveSearch does. ──
var HI_CSS=[
'.hi-panel{position:absolute;z-index:6;top:83px;right:7px;display:flex;flex-direction:column;border-radius:8px;background:var(--wt-chrome);box-shadow:inset 0 0 0 1px var(--wt-border-solid),0 4px 12px rgba(0,0,0,.14);font:11px var(--dk-font);color:var(--wt-fg);overflow:hidden}',
'.hi-panel.dark{box-shadow:inset 0 0 0 1px var(--wt-border-solid),0 4px 12px rgba(0,0,0,.35)}',
'.hi-head{height:28px;flex:0 0 28px;display:flex;align-items:center;gap:6px;padding:0 10px}',
'.hi-head svg{width:12px;height:12px;flex:0 0 12px;color:var(--wt-sec)}',
'.hi-head svg *{fill:none;stroke:currentColor;stroke-width:1.4;stroke-linecap:round;stroke-linejoin:round}',
'.hi-title{font-weight:600;white-space:nowrap}',
'.hi-badge{font:500 10px var(--dk-font);color:var(--wt-sec);padding:1px 5px;border-radius:99px;background:rgba(var(--wt-fg-rgb),.08);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.hi-sp{flex:1}',
'.hi-btn{width:20px;height:20px;flex:0 0 20px;padding:0;border:0;background:none;color:var(--wt-sec);display:inline-flex;align-items:center;justify-content:center;border-radius:5px}',
'.hi-btn svg{width:10px;height:10px}',
'.hi-btn svg *{fill:none;stroke:currentColor;stroke-width:1.5;stroke-linecap:round;stroke-linejoin:round}',
'.hi-list{border-top:1px solid rgba(var(--wt-fg-rgb),.08);max-height:240px;overflow-y:auto;padding:5px;display:flex;flex-direction:column;gap:2px}',
'.hi-row{display:flex;align-items:flex-start;gap:6px;padding:5px 8px;border-radius:6px;cursor:default}',
'.hi-row.sel{background:var(--wt-accent);color:var(--wt-accent-fg)}',
'.hi-text{flex:1;min-width:0;display:flex;flex-direction:column;gap:2px}',
'.hi-m{font:11.5px/15px ui-monospace,"SF Mono",Menlo,monospace;white-space:pre-wrap;word-break:break-all;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:2;overflow:hidden}',
'.hi-row.sel .hi-m{-webkit-line-clamp:4}',
'.hi-c{font:11px/14px ui-monospace,"SF Mono",Menlo,monospace;color:var(--wt-sec);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.hi-row.sel .hi-c,.hi-row.sel .hi-btn{color:rgba(255,255,255,.78)}',
'.hi-m mark{background:rgba(231,180,113,.75);color:inherit;font-weight:600;border-radius:2px}',
'.hi-panel.dark .hi-m mark{background:rgba(128,93,57,.75)}',
'.hi-row.sel .hi-m mark{background:rgba(255,255,255,.26)}',
'.hi-row .hi-btn.ok{color:#34c759}',
'.hi-panel.ph{position:static;margin:0 8px 8px;flex:0 0 auto;max-height:38%;font-size:13px}',
'.hi-panel.ph .hi-list{max-height:none;flex:1;min-height:0}',
'.hi-panel.ph .hi-m{font-size:13px;line-height:17px}'
].join('\n');
var HI_SVG={clock:'<svg viewBox="0 0 12 12" aria-hidden="true"><path d="M1.6 6a4.4 4.4 0 1 0 1.3-3.1M1.4 1.6v2h2M6 3.6V6l1.7 1"/></svg>',
  up:'<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 6.4l3-3 3 3"/></svg>',down:'<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 3.6l3 3 3-3"/></svg>',
  copy:'<svg viewBox="0 0 10 10" aria-hidden="true"><rect x="3.2" y="3.2" width="5.6" height="5.6" rx="1"/><path d="M6.8 1.6H2.4a.8.8 0 0 0-.8.8v4.4"/></svg>',
  ok:'<svg viewBox="0 0 10 10" aria-hidden="true"><path d="M2 5.2l2 2 4-4.6"/></svg>'};
function fmt(s){var a=arguments,i=1;return T(s).replace(/%d/g,function(){return String(a[i++]);});}
// The match's line, around its first hit when long, with every hit marked.
function hiSnippet(text,q){
  var low=text.toLowerCase(),ql=q.toLowerCase(),at=low.indexOf(ql),shown=text;
  if(Array.from(text).length>160&&at>=0){var st0=Math.max(0,at-36),end=Math.min(text.length,st0+160);shown=(st0>0?'…':'')+text.slice(st0,end)+(end<text.length?'…':'');}
  var out=document.createDocumentFragment(),l2=shown.toLowerCase(),i=0;
  if(!ql){out.appendChild(document.createTextNode(shown));return out;}
  for(var j=l2.indexOf(ql);j>=0;j=l2.indexOf(ql,i)){out.appendChild(document.createTextNode(shown.slice(i,j)));var m=document.createElement('mark');m.textContent=shown.slice(j,j+ql.length);out.appendChild(m);i=j+ql.length;}
  out.appendChild(document.createTextNode(shown.slice(i)));return out;
}
// The phone's Text sheet: the same history matches in a list above its buttons; a tap copies one.
var phHist={timer:0,seq:0,el:null};
G._wbPhoneHist=function(q,t,sheet){
  clearTimeout(phHist.timer);var seq=++phHist.seq;
  function drop(){if(phHist.el&&phHist.el.parentNode)phHist.el.parentNode.removeChild(phHist.el);}
  if(!q){drop();return;}
  phHist.timer=setTimeout(function(){
    P.api('POST',{action:'searchHistory',pane:P.focusedPaneId(),query:q,have:t.buffer.normal.length,transcript:true}).then(function(j){
      if(seq!==phHist.seq)return;var ms=j.matches||[];if(!ms.length){drop();return;}
      if(!document.getElementById('hi-css')){var css=document.createElement('style');css.id='hi-css';css.textContent=HI_CSS;document.head.appendChild(css);}
      var box=phHist.el||(phHist.el=document.createElement('div'));box.className='hi-panel ph';box.textContent='';box.classList.toggle('dark',PR.isDark());
      var head=document.createElement('div');head.className='hi-head';head.innerHTML=HI_SVG.clock;
      var title=document.createElement('span');title.className='hi-title';title.textContent=fmt('History Matches (%d)',j.total||ms.length);head.appendChild(title);box.appendChild(head);
      var list=document.createElement('div');list.className='hi-list';
      ms.forEach(function(m){var row=document.createElement('div');row.className='hi-row';var tx=document.createElement('div');tx.className='hi-m';tx.appendChild(hiSnippet(m.text,q));row.appendChild(tx);
        row.addEventListener('click',function(){P.copyText(m.text);});list.appendChild(row);});
      box.appendChild(list);
      var foot=sheet.querySelector('#ts-foot');if(box.parentNode!==sheet)sheet.insertBefore(box,foot);
    }).catch(function(e){P.log('pal:history',e);});
  },300);
};
G._wbHist=function(f){
  if(!f.hist)f.hist=histState(f);
  f.hist.ask();
};
function histState(f){
  if(!document.getElementById('hi-css')){var css=document.createElement('style');css.id='hi-css';css.textContent=HI_CSS;document.head.appendChild(css);}
  var H={matches:[],total:0,sel:null,q:'',timer:0,seq:0,collapsed:false,copied:-1,el:null};
  function vt(){var r=f.results;return r&&r.resultCount>0?r:null;}
  function term(){return P.term(f.pane);}
  // The app's count text, its own matches and the history's together.
  function count(){
    var q=f.input.value,r=vt(),n=H.total;if(!q||!n)return;
    if(H.sel!=null)P.findCount(f,fmt('History %d of %d',H.sel+1,n),false);
    else if(r&&r.resultIndex>=0)P.findCount(f,(r.resultCount-r.resultIndex)+'/'+r.resultCount+' · +'+n,false);
    else P.findCount(f,fmt('%d in history',n),false);
  }
  function draw(){
    var show=f.open&&!!f.input.value&&H.matches.length>0,e=P.entry(f.pane);
    if(!show){if(H.el&&H.el.parentNode)H.el.parentNode.removeChild(H.el);return;}
    if(!H.el){H.el=document.createElement('div');H.el.className='hi-panel';H.el.addEventListener('mousedown',function(ev){ev.stopPropagation();ev.preventDefault();});}
    var p=H.el;p.textContent='';p.classList.toggle('dark',PR.isDark());p.style.width=f.bar.style.width;p.style.top=(f.bar.offsetTop+f.bar.offsetHeight+6)+'px';
    if(e&&p.parentNode!==e.card)e.card.appendChild(p);
    var head=document.createElement('div');head.className='hi-head';head.innerHTML=HI_SVG.clock;
    var title=document.createElement('span');title.className='hi-title';title.textContent=fmt('History Matches (%d)',H.total);head.appendChild(title);
    var badge=document.createElement('span');badge.className='hi-badge';badge.textContent=H.matches[0].source==='Scrollback'?T('Scrollback'):H.matches[0].source;head.appendChild(badge);
    var sp=document.createElement('span');sp.className='hi-sp';head.appendChild(sp);
    var t=term();
    if(t&&t.buffer&&t.buffer.active.type==='alternate'){head.appendChild(hiBtn(HI_SVG.up,'Scroll terminal up to browse history',function(){t.scrollLines(-8);}));}
    head.appendChild(hiBtn(H.collapsed?HI_SVG.down:HI_SVG.up,H.collapsed?'Expand History Matches':'Collapse History Matches',function(){H.collapsed=!H.collapsed;draw();}));
    p.appendChild(head);
    if(H.collapsed)return;
    var list=document.createElement('div');list.className='hi-list';
    H.matches.forEach(function(m,i){
      var sel=H.sel===i,row=document.createElement('div');row.className='hi-row'+(sel?' sel':'');
      var tx=document.createElement('div');tx.className='hi-text';
      function ctx(s){if(sel&&s){var c=document.createElement('div');c.className='hi-c';c.textContent=s;tx.appendChild(c);}}
      ctx(m.before);
      var main=document.createElement('div');main.className='hi-m';main.appendChild(hiSnippet(m.text,H.q));tx.appendChild(main);
      ctx(m.after);row.appendChild(tx);
      var cp=hiBtn(H.copied===i?HI_SVG.ok:HI_SVG.copy,'Copy matched text',function(){
        P.copyText(sel?[m.before,m.text,m.after].filter(Boolean).join('\n'):m.text);H.copied=i;draw();
        setTimeout(function(){if(H.copied===i){H.copied=-1;draw();}},1200);});
      if(H.copied===i)cp.classList.add('ok');
      row.appendChild(cp);
      row.addEventListener('click',function(){H.sel=i;draw();count();try{f.input.focus({preventScroll:true});}catch(_e){f.input.focus();}});
      list.appendChild(row);
    });
    p.appendChild(list);
    var s=H.sel!=null&&list.children[H.sel];
    if(s){var top=s.offsetTop-list.clientHeight/2+s.offsetHeight/2;list.scrollTop=Math.max(0,top);}
  }
  function hiBtn(svg,tip,fn){var b=document.createElement('button');b.type='button';b.className='hi-btn';b.innerHTML=svg;b.setAttribute('aria-label',T(tip));b.title=T(tip);b.addEventListener('click',function(ev){ev.stopPropagation();fn();});return b;}
  H.sync=function(){if(!f.open||!f.input.value){H.matches=[];H.total=0;H.sel=null;}count();draw();};
  // Asked a moment after the query settles, once xterm has counted its own matches.
  H.ask=function(){
    clearTimeout(H.timer);
    H.timer=setTimeout(function(){
      var q=f.input.value,t=term(),seq=++H.seq;if(!q||!t)return;
      var alt=t.buffer.active.type==='alternate',have=t.buffer.normal.length;
      P.api('POST',{action:'searchHistory',pane:f.pane,query:q,have:have,transcript:alt||!vt()}).then(function(j){
        if(seq!==H.seq||f.input.value!==q)return;
        H.q=q;H.matches=j.matches||[];H.total=j.total||0;
        H.sel=H.matches.length&&!vt()?0:null;
        H.sync();
      }).catch(function(e){if(seq===H.seq){H.matches=[];H.total=0;H.sel=null;H.sync();}P.log('pal:history',e);});
    },220);
  };
  // ↩ (older) and ⇧↩ (newer) through the page's matches and then the history's; true when the
  // history took the step.
  H.step=function(how){
    var n=H.matches.length,older=how==='older',r=vt();if(!n)return false;
    var done=function(){draw();count();return true;};
    if(!r){H.sel=H.sel==null?(older?0:n-1):(older?(H.sel+1)%n:(H.sel-1+n)%n);return done();}
    if(H.sel!=null){
      if(older){if(H.sel+1<n){H.sel++;return done();}H.sel=null;draw();return false;}
      if(H.sel>0){H.sel--;return done();}
      H.sel=null;return done();
    }
    if(r.resultIndex<0)return false;
    var selected=r.resultCount-1-r.resultIndex;
    if(older&&selected+1>=r.resultCount){H.sel=0;return done();}
    if(!older&&selected===0){H.sel=n-1;return done();}
    return false;
  };
  return H;
}


// ── Floating panes (FloatingPane.swift, WorkspaceView's floating canvas): layers over the tiled
// panes, each its own split tree at a frame in fractions of the canvas; minimized layers wait as
// capsules at the bottom right. The page's stage asks for them (G._wbFloat); the server keeps them
// for the app and every page (floatPane, dockPane, setLayers, newFloatingPane). ──
var FL_CSS=[
'.fl-canvas{position:absolute;inset:0;pointer-events:none;z-index:4}',
'body.dk-compact .fl-canvas{inset:5px}',
'.fl-group{position:absolute;pointer-events:auto;display:flex;border-radius:10px}',
'.fl-group:has(.pane-card.focused){z-index:60}',
'.fl-back{position:absolute;inset:0;border-radius:10px;background:var(--wt-bg);box-shadow:0 5px 16px rgba(0,0,0,.14);pointer-events:none}',
'.fl-group>.pane-card,.fl-group>.split-node{position:relative;flex:1 1 0;min-width:0;min-height:0}',
'.fl-group .split-divider{flex:0 0 0!important;margin:0!important;z-index:3}',
'.fl-group .split-divider.columns{width:8px;margin:0 -4px!important}',
'.fl-group .split-divider.rows{height:8px;margin:-4px 0!important}',
'.fl-group .pane-card{border-radius:0}',
'.fl-group .pane-card.fl-tl{border-top-left-radius:10px}.fl-group .pane-card.fl-tr{border-top-right-radius:10px}',
'.fl-group .pane-card.fl-bl{border-bottom-left-radius:10px}.fl-group .pane-card.fl-br{border-bottom-right-radius:10px}',
'body.dk-noheaders .fl-group .pane-header{display:flex!important}',
'.fl-h{position:absolute;z-index:5}',
'.fl-h[data-e=t],.fl-h[data-e=b]{left:8px;right:8px;height:8px;cursor:ns-resize}.fl-h[data-e=t]{top:-4px}.fl-h[data-e=b]{bottom:-4px}',
'.fl-h[data-e=l],.fl-h[data-e=r]{top:8px;bottom:8px;width:8px;cursor:ew-resize}.fl-h[data-e=l]{left:-4px}.fl-h[data-e=r]{right:-4px}',
'.fl-h[data-e=tl],.fl-h[data-e=tr],.fl-h[data-e=bl],.fl-h[data-e=br]{width:16px;height:16px}',
'.fl-h[data-e=tl]{left:-8px;top:-8px;cursor:nwse-resize}.fl-h[data-e=br]{right:-8px;bottom:-8px;cursor:nwse-resize}',
'.fl-h[data-e=tr]{right:-8px;top:-8px;cursor:nesw-resize}.fl-h[data-e=bl]{left:-8px;bottom:-8px;cursor:nesw-resize}',
'.pane-root.zoomed .fl-group:has(.zoom-target){left:0!important;top:0!important;width:100%!important;height:100%!important;z-index:61}',
'.pane-root.zoomed .fl-h,.pane-root.zoomed .fl-bar,.pane-root.zoomed .fl-group:not(:has(.zoom-target)) .fl-back{display:none}',
'.fl-bar{position:absolute;right:12px;bottom:12px;display:flex;gap:8px;pointer-events:auto;z-index:80}',
'.fl-cap{display:flex;align-items:center;gap:8px;width:176px;height:30px;box-sizing:border-box;padding:0 12px 0 10px;border:0;border-radius:15px;',
'  background:#fff;box-shadow:inset 0 0 0 .5px rgba(0,0,0,.1),0 2px 6px rgba(0,0,0,.1);color:rgb(var(--wt-fg-rgb));font:13px var(--dk-font);',
'  transform-origin:100% 100%;transition:transform .12s ease-out;cursor:default;white-space:nowrap;overflow:hidden}',
'html[data-appearance=dark] .fl-cap{background:#1e1e1e;box-shadow:inset 0 0 0 .5px rgba(255,255,255,.1),0 2px 6px rgba(0,0,0,.3)}',
'.fl-cap:hover{transform:scale(1.03)}',
'.fl-cap .nav-icon-stack{flex:0 0 auto}',
'.fl-cap span{min-width:0;overflow:hidden;text-overflow:ellipsis}.fl-cap i{font-style:normal;color:var(--wt-sec)}'
].join('\n');
var FLT=(function(){
  var local={},built={},frameKey='',caps={},capOrder=[],capEls={},drag=null;
  function ids(node,out){out=out||[];if(!node)return out;if(node.type==='terminal'){out.push(node.pane);return out;}ids(node.first,out);ids(node.second,out);return out;}
  function sk(n){return !n?'':n.type==='terminal'?n.pane:'('+n.axis+' '+sk(n.first)+' '+sk(n.second)+')';}
  function css(){if(!document.getElementById('fl-style')){var st=el('style');st.id='fl-style';st.textContent=FL_CSS;document.head.appendChild(st);}}
  function canvas(){var r=P.stage();return r&&r.querySelector(':scope>.fl-canvas');}
  // What this page asked for and the tree does not show yet (a move, a minimize) wins for 3 s.
  function withLocal(tab,layers){
    var now=Date.now();
    return layers.map(function(l){
      var o=local[l.id];if(!o)return l;
      if(now-o.at>3000||((o.x==null||Math.abs(o.x-l.x)<1e-4&&Math.abs(o.y-l.y)<1e-4&&Math.abs(o.w-l.w)<1e-4&&Math.abs(o.h-l.h)<1e-4)&&(o.minimized==null||o.minimized===l.minimized))){delete local[l.id];return l;}
      var c=Object.assign({},l);['x','y','w','h','minimized'].forEach(function(k){if(o[k]!=null)c[k]=o[k];});return c;
    });
  }
  function key(layers){return layers.map(function(l){return l.id+(l.minimized?'-':':')+sk(l.layout);}).join('|');}
  function frames(layers){return layers.filter(function(l){return !l.minimized;}).map(function(l){return [l.id,l.x,l.y,l.w,l.h].join(',');}).join('|');}
  function pos(g,l){g.style.left=l.x*100+'%';g.style.top=l.y*100+'%';g.style.width=l.w*100+'%';g.style.height=l.h*100+'%';}
  // The group's outer corners are round, inner ones square (FloatingGeometry.corners).
  function corners(node,t,r,b,l){
    if(!node)return;
    if(node.type==='terminal'){var e=P.entry(node.pane);if(!e)return;var c=e.card.classList;c.toggle('fl-tl',t&&l);c.toggle('fl-tr',t&&r);c.toggle('fl-bl',b&&l);c.toggle('fl-br',b&&r);return;}
    if(node.axis==='rows'){corners(node.first,t,r,false,l);corners(node.second,false,r,b,l);}
    else{corners(node.first,t,false,b,l);corners(node.second,t,r,b,false);}
  }
  function build(root,layers,buildSplit,curve){
    css();
    var cv=el('div','fl-canvas'),seen={};
    layers.forEach(function(l){
      if(l.minimized)return;
      var g=el('div','fl-group');g.setAttribute('data-layer',l.id);pos(g,l);
      var back=el('div','fl-back');g.appendChild(back);
      g.appendChild(buildSplit(l.layout));
      ['t','b','l','r','tl','tr','bl','br'].forEach(function(e){var h=el('div','fl-h');h.setAttribute('data-e',e);g.appendChild(h);});
      corners(l.layout,true,true,true,true);
      Array.prototype.forEach.call(g.querySelectorAll('.pane-card'),function(c){c.classList.add('fl-card');});
      g.addEventListener('pointerdown',function(ev){down(ev,l,g);},true);
      g.addEventListener('dblclick',function(ev){var h=ev.target.closest('.pane-header');if(h&&!ev.target.closest('.pane-hdr-actions')){var id=P.cardPaneAt(h);if(id)P.toggleZoomPane(id);}});
      cv.appendChild(g);seen[l.id]=1;
      // A new layer's backdrop fades in on the layout spring; a removed one goes at once.
      if(curve&&!built[l.id])P.playAnimation(back,P.springFrames(curve,function(p){return {opacity:p};}),curve.duration);
    });
    built=seen;
    root.appendChild(cv);
    taskbar(cv,layers.filter(function(l){return l.minimized;}),curve);
    frameKey=frames(layers);
  }
  // Minimized layers as capsules (FloatingTaskbar): scale from 0.6 at the bottom right and fade,
  // in and out (`.transition(.scale(scale: 0.6, anchor: .bottomTrailing).combined(with: .opacity))`),
  // the others sliding along the row on the spring.
  function taskbar(cv,mins,curve){
    var bar=el('div','fl-bar'),next={},els={},order=mins.map(function(l){return l.id;}),slot=function(i,n){return 12+(n-1-i)*184;};
    mins.forEach(function(l){
      var pane=l.layout&&ids(l.layout)[0],meta=P.paneMeta(pane)||{},at=P.locateId(pane);
      var focus=at&&at.tab&&ids(l.layout).indexOf(P.tabFocus(at.tab.id))>=0?P.tabFocus(at.tab.id):pane;
      meta=P.paneMeta(focus)||meta;
      var b=el('button','fl-cap');b.type='button';b.setAttribute('data-layer',l.id);
      b.appendChild(P.iconStack([meta.icon||'terminal'],{small:true}));
      var t=el('span');t.appendChild(document.createTextNode(meta.title||T('Floating Window')));if(meta.path){var i=el('i',null,' '+meta.path);t.appendChild(i);}
      b.appendChild(t);
      var tip=T('Show %@').replace('%@',(meta.title||'')+(meta.path?' '+meta.path:''));b.setAttribute('aria-label',tip);b.setAttribute('data-tip',tip);b.setAttribute('data-keys',KEYS.label('minimizeFloating','⌥⌘M'));
      b.onclick=function(e){e.stopPropagation();restore(l.id);};
      bar.appendChild(b);next[l.id]=1;els[l.id]=b;
      if(curve&&!caps[l.id])P.playAnimation(b,P.springFrames(curve,function(p){return {opacity:p,transform:'scale('+(0.6+0.4*p).toFixed(4)+')'};}),curve.duration);
      else if(curve&&capOrder.indexOf(l.id)>=0){
        var dx=slot(order.indexOf(l.id),order.length)-slot(capOrder.indexOf(l.id),capOrder.length);
        if(dx)P.playAnimation(b,P.springFrames(curve,function(p){return {transform:'translateX('+(dx*(1-p)).toFixed(2)+'px)'};}),curve.duration);
      }
    });
    if(curve)capOrder.forEach(function(id,i){
      var old=capEls[id];if(next[id]||!old)return;
      old.style.cssText='position:absolute;right:'+slot(i,capOrder.length)+'px;bottom:12px;margin:0;pointer-events:none;transform-origin:100% 100%';
      cv.appendChild(old);
      var a=P.playAnimation(old,P.springFrames(curve,function(p){return {opacity:Math.max(0,1-p),transform:'scale('+(1-0.4*p).toFixed(4)+')'};}),curve.duration);
      var gone=function(){if(old.parentNode)old.parentNode.removeChild(old);};
      if(a)a.finished.then(gone,gone);else gone();
    });
    caps=next;capOrder=order;capEls=els;
    if(mins.length)cv.appendChild(bar);
  }
  function place(layers,curve){
    var k=frames(layers);if(k===frameKey||drag)return false;
    frameKey=k;var cv=canvas();if(!cv)return false;
    layers.forEach(function(l){var g=cv.querySelector('.fl-group[data-layer="'+l.id+'"]');if(g)pos(g,l);});
    P.refitSoon();return true;
  }
  function parked(layers){var out={};layers.forEach(function(l){if(l.minimized)ids(l.layout).forEach(function(id){out[id]=1;});});return out;}
  // Moving by the header (6 pt from the left to 133 pt from the right) and resizing by the edges.
  function down(ev,l,g){
    if(ev.button!==0)return;
    var edge=ev.target.closest('.fl-h'),hdr=ev.target.closest('.pane-header');
    if(!edge&&!hdr)return;
    if(hdr&&(ev.target.closest('.pane-hdr-actions')))return;
    var cv=g.parentNode,cr=cv.getBoundingClientRect(),gr=g.getBoundingClientRect();
    if(hdr&&!edge){var hr=hdr.getBoundingClientRect(),x=ev.clientX-hr.left;if(x<6||x>hr.width-133)return;}
    var id=P.cardPaneAt(ev.target.closest('.pane-card')||g.querySelector('.pane-card'));
    if(id)P.focusPane(id);
    ev.preventDefault();ev.stopPropagation();
    var min=P.minimumLayoutSize(l.layout,P.minimumPaneSize(),0);
    drag={l:l,g:g,e:edge?edge.getAttribute('data-e'):'',x0:ev.clientX,y0:ev.clientY,r:{x:gr.left-cr.left,y:gr.top-cr.top,w:gr.width,h:gr.height},cw:cr.width,ch:cr.height,min:min,moved:false};
    if(drag.e)P.holdGrid(1);
    try{g.setPointerCapture(ev.pointerId);}catch(_e){}
    g.onpointermove=move;g.onpointerup=g.onpointercancel=up;
  }
  function move(ev){
    if(!drag)return;
    var d=drag,dx=ev.clientX-d.x0,dy=ev.clientY-d.y0,r={x:d.r.x,y:d.r.y,w:d.r.w,h:d.r.h},e=d.e;
    if(!e){r.x+=dx;r.y+=dy;}
    else{
      if(e.indexOf('l')>=0){r.x+=dx;r.w-=dx;}if(e.indexOf('r')>=0)r.w+=dx;
      if(e.indexOf('t')>=0){r.y+=dy;r.h-=dy;}if(e.indexOf('b')>=0)r.h+=dy;
      // FloatingGeometry.clamped: never below the minimum, never past the canvas.
      var mw=Math.min(d.cw,d.min.w),mh=Math.min(d.ch,d.min.h);
      if(r.w<mw){if(e.indexOf('l')>=0)r.x-=mw-r.w;r.w=mw;}if(r.h<mh){if(e.indexOf('t')>=0)r.y-=mh-r.h;r.h=mh;}
      if(r.x<0){r.w+=r.x;r.x=0;}if(r.y<0){r.h+=r.y;r.y=0;}
    }
    r.w=Math.min(d.cw,r.w);r.h=Math.min(d.ch,r.h);
    r.x=Math.max(0,Math.min(d.cw-r.w,r.x));r.y=Math.max(0,Math.min(d.ch-r.h,r.y));
    d.f={x:r.x/d.cw,y:r.y/d.ch,w:r.w/d.cw,h:r.h/d.ch};d.moved=true;
    pos(d.g,d.f);
  }
  function up(ev){
    if(!drag)return;
    var d=drag;drag=null;
    try{d.g.releasePointerCapture(ev.pointerId);}catch(_e){}
    d.g.onpointermove=d.g.onpointerup=d.g.onpointercancel=null;
    if(d.e)P.holdGrid(-1);
    if(!d.moved||!d.f)return;
    local[d.l.id]={x:d.f.x,y:d.f.y,w:d.f.w,h:d.f.h,at:Date.now()};
    frameKey='';
    P.api('POST',{action:'setLayers',layers:[{id:d.l.id,x:d.f.x,y:d.f.y,w:d.f.w,h:d.f.h}]}).then(function(){return P.refresh();}).catch(P.fail);
  }
  function tab(){var at=P.locate();return at&&at.tab;}
  function layerOf(id){var t=P.locateId(id);t=t&&t.tab;return t&&(t.floating||[]).filter(function(l){return ids(l.layout).indexOf(id)>=0;})[0];}
  function after(j){if(j&&j.focusPane)P.setFocused(j.focusPane);return P.refresh().then(function(){P.syncPaneStage();if(j&&j.focusPane)P.focusPane(j.focusPane);});}
  // Float Pane: from where it is tiled (FloatingGeometry.initial); Dock Pane: back beside the
  // panes it left, else beside the first pane on its longer side (the server keeps the anchor).
  function toggle(id){
    id=id||P.focusedPaneId();if(!id)return;
    var lay=layerOf(id),cv=P.stage();
    if(lay){
      var t=tab(),first=t&&ids(t.layout)[0],r=first&&P.paneRect(first),dir='right';
      if(r){var min=P.minimumPaneSize();dir=r.width>=r.height?'right':'down';if(dir==='right'&&(r.width-8)/2<min.w&&(r.height-8)/2>=min.h)dir='down';else if(dir==='down'&&(r.height-8)/2<min.h&&(r.width-8)/2>=min.w)dir='right';}
      P.api('POST',{action:'dockPane',pane:id,direction:dir}).then(after).catch(P.fail);return;
    }
    var pr=P.paneRect(id),cr=cv&&cv.getBoundingClientRect(),body={action:'floatPane',pane:id};
    if(pr&&cr&&cr.width>0&&cr.height>0){
      var h=Math.min(pr.height,cr.height*0.6),y=pr.top-cr.top+pr.height/2-h/2;
      body.frame={x:(pr.left-cr.left)/cr.width,y:Math.max(0,y)/cr.height,w:pr.width/cr.width,h:h/cr.height};
    }
    P.api('POST',body).then(after).catch(P.fail);
  }
  // New Floating Pane: where Split Right would put it, floated.
  function newFloating(id){
    id=id||P.focusedPaneId();if(!id)return;
    var pr=P.paneRect(id),cv=P.stage(),cr=cv&&cv.getBoundingClientRect(),body={action:'newFloatingPane',pane:id};
    if(pr&&cr&&cr.width>0){var w=(pr.width-8)/2,h=Math.min(pr.height,cr.height*0.6);body.frame={x:(pr.left-cr.left+w+8)/cr.width,y:Math.max(0,pr.top-cr.top+pr.height/2-h/2)/cr.height,w:w/cr.width,h:h/cr.height};}
    P.api('POST',body).then(after).catch(P.fail);
  }
  var lastMin={};
  function setMin(list,on){
    if(!list.length)return;
    list.forEach(function(l){local[l.id]={minimized:on,at:Date.now()};});
    P.syncPaneStage();
    P.api('POST',{action:'setLayers',layers:list.map(function(l){return {id:l.id,minimized:on};})}).then(function(){return P.refresh();}).then(function(){P.syncPaneStage();}).catch(P.fail);
  }
  function current(){var t=tab();return t?withLocal(t,t.floating||[]):[];}
  // Minimize Floating Window (⌥⌘M): the focused pane's layer, else the last visible one; with
  // none visible, the last one minimized comes back (WorkspaceSession.toggleMinimizeFloating).
  function minimizeToggle(layerId){
    var ls=current(),t=tab();if(!ls.length||!t)return;
    var vis=ls.filter(function(l){return !l.minimized;});
    if(layerId){var l=ls.filter(function(x){return x.id===layerId;})[0];if(l)setMin([l],!l.minimized);return;}
    if(vis.length){var f=layerOf(P.focusedPaneId());var target=f&&!f.minimized?vis.filter(function(x){return x.id===f.id;})[0]:null;setMin([target||vis[vis.length-1]],true);return;}
    var back=(lastMin[t.id]||[]).filter(function(id){return ls.some(function(l){return l.id===id;});});
    var pick=back.length?ls.filter(function(l){return l.id===back[back.length-1];})[0]:ls[ls.length-1];
    restore(pick.id);
  }
  // Minimize Floating Windows (⌥⇧⌘↩): every visible layer, remembered; again brings them back.
  function minimizeAll(){
    var ls=current(),t=tab();if(!ls.length||!t)return;
    var vis=ls.filter(function(l){return !l.minimized;});
    if(vis.length){lastMin[t.id]=vis.map(function(l){return l.id;});setMin(vis,true);return;}
    var back=(lastMin[t.id]||[]).filter(function(id){return ls.some(function(l){return l.id===id;});});
    setMin(back.length?ls.filter(function(l){return back.indexOf(l.id)>=0;}):ls,false);lastMin[t.id]=[];
  }
  // Restored: its last focused pane takes focus.
  function restore(layerId){
    var l=current().filter(function(x){return x.id===layerId;})[0];if(!l)return;
    var t=tab();if(t&&lastMin[t.id])lastMin[t.id]=lastMin[t.id].filter(function(x){return x!==layerId;});
    var list=ids(l.layout),f=t&&P.tabFocus(t.id);P.setFocused(list.indexOf(f)>=0?f:list[0]);
    setMin([l],false);
  }
  return {local:withLocal,key:key,build:build,place:place,parked:parked,toggle:toggle,newFloating:newFloating,
    minimize:function(id){minimizeToggle(id);},minimizeToggle:function(){minimizeToggle();},minimizeAll:minimizeAll,restore:restore,layerOf:layerOf};
})();
G._wbFloat=FLT;

// ── The tab hover card (TabHoverCard): built here for the page, which shows and hides it ──
var STATE_CODE={working:1,done:2,blocked:3,error:4};
function buildHoverCard(t,sessionName){
  var card=el('div');card.id='dk-hover';
  var head=el('div','hc-head');
  head.appendChild(el('span','hc-title',t.title));
  var fp=t.panes.filter(function(p){return p.id===t.focused;})[0]||t.panes[0];
  if(!t.labelled&&fp&&fp.path){head.appendChild(document.createTextNode(' '));head.appendChild(el('span','hc-path',fp.path));}
  if(sessionName)card.appendChild(el('div','hc-session',sessionName));
  card.appendChild(head);
  var withTodos=t.panes.filter(function(p){return p.todos;})[0];
  if(withTodos){
    var td=withTodos.todos,all=td.done>=td.total,box=el('div','hc-todos');
    var h=el('div','hc-todo-head'+(all?' all':''));
    h.appendChild(el('span',null,all?P.L('dkAllToDosDone'):P.L('dkToDos')));h.appendChild(el('span',null,td.done+'/'+td.total));
    var bar=el('span','hc-bar'),fill=el('i');fill.style.width=Math.round(100*td.done/Math.max(1,td.total))+'%';bar.appendChild(fill);h.appendChild(bar);
    box.appendChild(h);
    if(td.current&&!all)box.appendChild(el('div','hc-cur',td.current));
    card.appendChild(box);
  }
  var rows=t.panes.length>1||t.panes.some(function(p){return !!p.activity;});
  if(rows){
    var list=el('div','hc-panes');
    t.panes.forEach(function(p){
      var row=el('div','hc-pane'),l1=el('div','hc-l1');
      var img=document.createElement('img');img.alt='';img.src=P.iconURL(p.icon||'terminal');l1.appendChild(img);
      l1.appendChild(el('span','hc-pt',p.title));
      var st=P.stateLabel(p);if(st)l1.appendChild(el('span','hc-st s'+(STATE_CODE[p.activity]||0),st));
      row.appendChild(l1);
      if(p.path)row.appendChild(el('div','hc-l2',p.path));
      row.addEventListener('click',function(){P.hideHoverCard(true);P.open(p.id);});
      list.appendChild(row);
    });
    card.appendChild(list);
    card.classList.add('rows');
    card.style.paddingBottom='5px';
  }else card.style.padding=withTodos?'8.5px 5px 8.5px':'4.5px 5px 5.5px';
  return card;
}
function placeHoverCard(card,anchor,where){
  var r=anchor.getBoundingClientRect?anchor.getBoundingClientRect():anchor,v=P.vp();
  card.style.left='0px';card.style.top='0px';
  var cw=card.offsetWidth,w=Math.min(280,Math.max(r.width-2,cw));
  card.style.width=w+'px';
  var h=card.offsetHeight,left,top;
  if(where==='below'){left=r.left+r.width/2-w/2;top=r.bottom+4;}
  else if(where==='left'){left=r.left-4-w;top=r.top+1;}
  else{left=r.right+4;top=r.top+1;}
  left=Math.max(8,Math.min(v.w-8-w,left));top=Math.max(8,Math.min(v.h-8-h,top));
  card.style.left=Math.round(left)+'px';card.style.top=Math.round(top)+'px';
}

// ── Move Pane to New Tab / Move Pane to Tab… (the app's paneTabDestinations) ──
function paneDestinations(){
  var c=ctx(),f=c.focused;if(!f||!c.tab)return [];
  return tabsOf(c).filter(function(t){return t.id!==c.tab.id;}).map(function(t){
    var p=t.panes.filter(function(x){return x.id===t.focused;})[0]||t.panes[0]||{};
    return {tab:t,title:t.labelled?t.title:[p.title||t.title,P.displayPath(p.path||'')].filter(Boolean).join(' ')};
  });
}
// To a new tab the pane goes unselected: a page showing that pane stays on its tab's other pane.
function movePaneTo(pane,tabId){
  var body={action:'movePaneToTab',pane:pane};if(tabId)body.tab=tabId;
  var at=P.locateId(pane),stay=at&&at.tab.panes.filter(function(p){return p.id!==pane;})[0];
  P.api('POST',body).then(function(j){
    return P.refresh().then(function(){if(tabId&&j&&j.pane)P.open(j.pane);else if(stay&&P.locate()&&P.locate().pane.id===pane)P.open(stay.id);else P.syncPaneStage();});
  }).catch(P.fail);
}

// ── Jump to Previous / Next Prompt (⌘↑ / ⌘↓): the prompt marks the terminal keeps, as the app's
// scroll-to-prompt relative to the top of the view; no prompt that way leaves the view as it is. ──
function jumpToPrompt(d){
  var e=P.entry(P.focusedPaneId()),s=e&&e.session,t=s&&s.term;if(!t)return;
  var b=t.buffer.active;if(b.type!=='normal')return;
  var top=b.viewportY,lines=(s.prompts||[]).filter(function(m){return !m.isDisposed&&m.line>=0;}).map(function(m){return m.line;}).sort(function(a,x){return a-x;});
  var to=null;
  if(d<0){for(var i=lines.length-1;i>=0;i--)if(lines[i]<top){to=lines[i];break;}}
  else{for(var k=0;k<lines.length;k++)if(lines[k]>top){to=lines[k];break;}}
  if(to!=null)t.scrollToLine(Math.min(to,b.baseY));
}

// ── Activity sounds (ProgramActivityAudio): the app's seven, fetched once with their SRI and
// decoded with Web Audio; one plays at a time. ──
var SOUND_NAMES=['attention','warning','error','success','ready','loading','tap'];
var DEFAULT_SOUND={working:'loading',blocked:'attention',error:'error',done:'success'};
var SND=(function(){
  var ctxA=null,buffers=null,loading=null,current=null;
  function load(){
    if(loading)return loading;
    var opts={credentials:'same-origin'};if(G._WB_SOUNDS_SRI&&String(G._WB_SOUNDS_SRI).indexOf('sha')===0)opts.integrity=G._WB_SOUNDS_SRI;
    loading=G._wbFetch((G._WB_ASSET_BASE||'/_assets')+'/fugue-sounds.bin',opts,60000).then(function(r){if(!r.ok)throw new Error('sounds '+r.status);return r.arrayBuffer();}).then(function(buf){
      var v=new DataView(buf),n=v.getUint32(4,true),head=JSON.parse(new TextDecoder().decode(new Uint8Array(buf,8,n))),base=8+n,out={};
      return Promise.all(Object.keys(head).map(function(k){
        return ctxA.decodeAudioData(buf.slice(base+head[k][0],base+head[k][0]+head[k][1])).then(function(a){out[k]=a;});
      })).then(function(){buffers=out;return out;});
    }).catch(function(e){loading=null;P.log('sounds',e);throw e;});
    return loading;
  }
  function play(name){
    if(SOUND_NAMES.indexOf(name)<0)return;
    var AC=G.AudioContext||G.webkitAudioContext;if(!AC)return;
    if(!ctxA)ctxA=new AC();
    if(ctxA.state==='suspended'){try{ctxA.resume();}catch(_e){}}
    (buffers?Promise.resolve(buffers):load()).then(function(b){
      if(current){try{current.stop();}catch(_e){}}
      var src=ctxA.createBufferSource();src.buffer=b[name];src.connect(ctxA.destination);src.start();current=src;
      src.onended=function(){if(current===src)current=null;};
    }).catch(function(){});
  }
  return {play:play};
})();
function soundOf(state){var v=PR.get()['status.'+state+'.soundChoice'];return SOUND_NAMES.indexOf(v)>=0?v:DEFAULT_SOUND[state];}
function soundOn(state){var v=PR.get()['status.'+state+'.sound'];return state==='working'?v===true:v!==false;}
// What the page's activity watch calls on a state change (the app's deliverStatusAlert).
function stateSound(state){if(PR.get().playSounds!==false&&soundOn(state)&&DEFAULT_SOUND[state])SND.play(soundOf(state));}

// ── Change Shortcut… and ⌘↩ on a row (the app records a binding): web-local bindings kept by
// the server with the other preferences (`shortcuts`: command → shortcut, "" for none). A key the
// browser keeps for itself cannot be bound. The page lists the app's catalogue (ShortcutCatalog
// .paletteSections) in its order and with its keys; [id, title, default key, flag]: 'x' an action
// only the Mac app has (dimmed, cannot be recorded), 'h' a binding the page keeps but the app's
// catalogue does not list. ──
var KEY_IDS=[
  ['Window',[['newWindow','New Window','⌘N','x'],['closeWindow','Close Window','⇧⌘W','x'],['toggleFullScreen','Toggle Full Screen','⌃⌘F'],['closePane','Close','⌘W']]],
  ['App',[['palette','Command Palette…','⇧⌘P'],['settings','Settings…','⌘,','x'],['diagnostics','Fugue Diagnostics','⇧⌘,','x'],['openOnboarding','Open Onboarding Session…','','x'],
    ['grantPermissions','Grant System Permissions…','','x'],['toggleVisibility','Toggle Visibility','','x'],['copyVersionInfo','Copy Version Info','','x'],['copyDebugInfo','Copy Debug Info','','x'],
    ['installUpdate','Install Update','⇧⌘U','x'],['relaunchUpdateWhenIdle','Relaunch when Idle','⌥⇧⌘U','x'],['dismissNotice','Dismiss Notice','⇧⌘.','x'],['changeShortcut','Change Shortcut…',''],
    ['installAgents','Install Fugue for Agents','','x']]],
  ['Session',[['newSession','New Session','⇧⌘N'],['changeSession','Change Session…','⌘K'],['nextSession','Next Session',''],['previousSession','Previous Session',''],
    ['renameWorkspace','Rename Session',''],['closeSession','Close Session',''],['refreshSessions','Refresh Sessions','⌘R'],['collapseSession','Collapse Session',''],
    ['expandSession','Expand Session',''],['collapseOtherSessions','Collapse Other Sessions','']]],
  ['Tab',[['newTab','New Tab','⌘T'],['closeTab','Close Tab','⌥⌘W'],['renameTab','Rename Tab',''],['nextTab','Show Next Tab','⌃⇥'],['previousTab','Show Previous Tab','⌃⇧⇥'],
    ['moveTabLeft','Move Tab Backward','⌃⇧⇞'],['moveTabRight','Move Tab Forward','⌃⇧⇟'],['moveTabToWindow','Move Tab to New Window','','x'],['closeOtherTabs','Close Other Tabs','','h']]],
  ['Pane',[['splitLeft','Split Pane Left','⇧⌘←'],['splitColumns','Split Pane Right','⌘D'],['splitUp','Split Pane Up','⇧⌘↑'],['splitRows','Split Pane Down','⇧⌘D'],['splitBestFit','Split Pane Best Fit','⌘↩'],
    ['focusPaneDirection.0','Focus Pane Left','⌥⌘←'],['focusPaneDirection.1','Focus Pane Right','⌥⌘→'],['focusPaneDirection.2','Focus Pane Up','⌥⌘↑'],['focusPaneDirection.3','Focus Pane Down','⌥⌘↓'],
    ['nextPane','Focus Next Pane','⌘]'],['previousPane','Focus Previous Pane','⌘['],
    ['movePaneDirection.0','Move Pane Left','⌥⇧⌘←'],['movePaneDirection.1','Move Pane Right','⌥⇧⌘→'],['movePaneDirection.2','Move Pane Up','⌥⇧⌘↑'],['movePaneDirection.3','Move Pane Down','⌥⇧⌘↓'],
    ['floatPane','Float Pane','⌥⌘↩'],['minimizeFloating','Minimize Floating Window','⌥⌘M'],['minimizeAllFloating','Minimize Floating Windows','⌥⇧⌘↩'],['zoomPane','Zoom Pane','⇧⌘↩'],
    ['closePaneOnly','Close Pane',''],['balanceSplits','Balance Splits',''],['movePaneToNewTab','Move Pane to New Tab',''],['movePaneToTab','Move Pane to Tab…',''],
    ['goToDirectory','Go to Directory…','⇧⌘G'],['insertPath','Insert Path…','⌃⌘I'],['copyPaneID','Copy Pane ID',''],['jumpToPreviousPrompt','Jump to Previous Prompt','⌘↑'],['jumpToNextPrompt','Jump to Next Prompt','⌘↓'],
    ['clearTerminal','Clear Terminal',''],['resetTerminal','Reset Terminal',''],['agentRelay','Relay to Agent…','⌥⌘R','h'],['newFloatingPane','New Floating Pane','','h']]],
  ['Find',[['find','Find…','⌘F'],['findOlder','Find Next','⌘G'],['findNewer','Find Previous','⇧⌘G']]],
  ['View',[['largerFont','Increase Font Size','⌘+'],['smallerFont','Decrease Font Size','⌘-'],['resetFont','Reset Font Size','⌘0'],['toggleSidebar','Toggle Sidebar','⌘/'],
    ['activity','Toggle Activity','⌘.'],['showActivityBySession','Show Activity by Session',''],['showActivityByPriority','Show Activity by Priority',''],['filterSidebar','Focus Tab Filter',''],
    ['toggleTabStyle','Toggle Tab Style','⇧⌘S'],['subpage.theme','Change Theme…',''],['copyConfigurationPath','Copy Config File Path','','x'],['reloadConfiguration','Reload Config','','x'],
    ['goToAnything','Go to Anything','⌘P','h']]]
];
// The browser's own keys: a page never sees them, or the browser acts first (inventory § 11).
var BROWSER_KEYS=['⌘N','⌘T','⌘W','⇧⌘W','⌘Q','⌘H','⌘M','⌃⇥','⌃⇧⇥','⇧⌘[','⇧⌘]','⌃⌘F','⇧⌘N','⇧⌘T','⌥⌘I','⌥⌘J','⌥⌘C','⌘L'].concat([1,2,3,4,5,6,7,8,9].map(function(n){return '⌘'+n;}));
var KEYS=(function(){
  var defaults={},titles={},rec=null;
  // Only what the page can run is recorded, or owns a key in a conflict.
  KEY_IDS.forEach(function(sec){sec[1].forEach(function(r){defaults[r[0]]=r[2];if(r[3]!=='x')titles[r[0]]=r[1];});});
  function user(){var u=PR.get().shortcuts;return u&&typeof u==='object'?u:{};}
  function of(id){var u=user();return Object.prototype.hasOwnProperty.call(u,id)?u[id]:defaults[id];}
  function label(id,fallback){var u=user();return Object.prototype.hasOwnProperty.call(u,id)?u[id]:(defaults[id]!=null?defaults[id]:fallback||'');}
  var NAMED={ArrowUp:'↑',ArrowDown:'↓',ArrowLeft:'←',ArrowRight:'→',Enter:'↩',Tab:'⇥',Escape:'⎋',Backspace:'⌫',' ':'Space',PageUp:'⇞',PageDown:'⇟',Delete:'⌦',Home:'↖',End:'↘'};
  // The app's notation: ⌃⌥⇧⌘ then the key (ShortcutStroke.label).
  function stroke(e){
    var k=NAMED[e.key]||null;
    if(!k){var c=e.code||'';
      if(/^Key[A-Z]$/.test(c))k=c.slice(3);else if(/^Digit\d$/.test(c))k=c.slice(5);else if(/^F\d+$/.test(c))k=c;
      else{var m={Minus:'-',Equal:'=',BracketLeft:'[',BracketRight:']',Semicolon:';',Quote:"'",Comma:',',Period:'.',Slash:'/',Backslash:'\\',Backquote:'`'}[c];k=m||(e.key&&e.key.length===1?e.key.toUpperCase():null);}}
    if(!k||/^(Shift|Control|Alt|Meta)$/.test(e.key))return null;
    if(k==='='&&e.shiftKey)k='+';
    return (e.ctrlKey?'⌃':'')+(e.altKey?'⌥':'')+(e.shiftKey&&k!=='+'?'⇧':'')+(e.metaKey?'⌘':'')+k;
  }
  function owner(s,except){var hit=null;Object.keys(titles).some(function(id){if(id!==except&&of(id)===s){hit=id;return true;}return false;});return hit;}
  // The page's key handler asks first: 2 while recording (the palette takes the key), a command
  // id for a binding made here, 1 for a default that moved elsewhere (nothing runs), 0 otherwise.
  // The defaults of the commands this file brings (the page has the others' keys).
  var OWN=['floatPane','minimizeFloating','minimizeAllFloating','agentRelay','jumpToPreviousPrompt','jumpToNextPrompt','insertPath','closeTab',
    'movePaneDirection.0','movePaneDirection.1','movePaneDirection.2','movePaneDirection.3'];
  function match(e){
    if(rec)return 2;
    if(!(e.metaKey||e.ctrlKey||e.altKey))return 0;
    var s=stroke(e);if(!s)return 0;
    var u=user();
    for(var id in u){if(u[id]===s&&titles[id])return id;}
    for(var d in defaults){if(defaults[d]===s&&Object.prototype.hasOwnProperty.call(u,d))return 1;}
    for(var i=0;i<OWN.length;i++){if(defaults[OWN[i]]===s){
      if(OWN[i].indexOf('jumpTo')===0&&!(document.activeElement&&document.activeElement.closest&&document.activeElement.closest('.xterm')))return 0;
      return OWN[i];}}
    return 0;
  }
  function save(id,s){var u=Object.assign({},user());if(s===defaults[id])delete u[id];else u[id]=s;PR.set({shortcuts:u});}
  return {label:label,of:of,stroke:stroke,owner:owner,match:match,save:save,defaults:defaults,titles:titles,
    recording:function(){return rec;},begin:function(id,title,back){rec={id:id,title:title,back:back,msg:'',conflict:null};},end:function(){var r=rec;rec=null;return r;}};
})();
// Ahead of the page's own key handlers (a window listener in the capture phase runs first): a
// shortcut being recorded, a binding made here, a default moved away, and this file's own keys.
G.addEventListener('keydown',function(e){
  if(!P.isDesktopDocked())return;
  var r=KEYS.recording();
  if(r&&st.open){if(!r.conflict)recordKey(e);return;}
  if(G._wbDeck&&G._wbDeck.key(e))return;
  var t=e.target;if(t&&t.closest&&t.closest('input,textarea:not(.xterm-helper-textarea),[contenteditable]'))return;
  var id=KEYS.match(e)||reservedKey(e);if(!id)return;
  e.preventDefault();e.stopPropagation();
  if(id!==1&&id!==2)runBound(id);
},true);
// The app's keys a browser keeps for itself: a page gets them in full screen with the keyboard
// locked (Chromium), and ⌘1–9 in an ordinary tab where the browser lets it. When the page does get
// one, it does what the app does. ⌘L, which the app does not use, does nothing while locked (the
// browser would show its address bar); the others (⌘N, ⇧⌘W, ⌘Q…) stay the browser's. The keypad's
// digits count as ⌘1–9 too: the app compares the typed character.
function reservedKey(e){
  var c=e.code||'',m=e.metaKey,x=e.ctrlKey,a=e.altKey,s=e.shiftKey,d=/^(?:Digit|Numpad)([1-9])$/.exec(c);
  if(a)return 0;
  if(m&&x&&!s&&c==='KeyF')return 'toggleFullScreen';
  if(x&&!m&&e.key==='Tab')return s?'previousTab':'nextTab';
  if(!m||x)return 0;
  if(s)return c==='BracketRight'?'nextTab':c==='BracketLeft'?'previousTab':0;
  if(d)return 'chooseTab.'+(d[1]==='9'?-1:d[1]-1);
  return c==='KeyT'?'newTab':c==='KeyW'?'closePane':c==='KeyL'&&FS.locked?1:0;
}
// ⌘1–8: the session's tab at that place, ⌘9 its last tab (the app's Go to Tab, selectTab(index:)).
function chooseTab(i){
  var s=P.currentSession(),tabs=s?s.tabs:[],t=tabs[i<0?tabs.length-1:i];
  if(t)P.open(P.tabTarget(t));
}
// Toggle Full Screen (⌃⌘F and its row): the page fills the screen, then locks the keyboard where the
// browser can (navigator.keyboard, Chromium), so the app's keys above reach it. Holding Esc, ⌃⌘F or
// the row leave full screen, which ends the lock. Safari and Firefox have full screen alone.
var FS={locked:false,toggle:function(){
  var d=document,el=d.documentElement;
  try{
    if(d.fullscreenElement){var x=d.exitFullscreen();if(x&&x.catch)x.catch(function(e){P.log('pal:fullscreen',e);});return;}
    var go=el.requestFullscreen||el.webkitRequestFullscreen;if(!go)return;
    var p=go.call(el);
    var lock=function(){var k=navigator.keyboard;if(!k||!k.lock||!d.fullscreenElement)return;
      k.lock().then(function(){FS.locked=!!d.fullscreenElement;},function(e){FS.locked=false;P.log('pal:keyboardLock',e);});};
    if(p&&p.then)p.then(lock,function(e){P.log('pal:fullscreen',e);});else setTimeout(lock,0);
  }catch(e){P.log('pal:fullscreen',e);}
}};
document.addEventListener('fullscreenchange',function(){
  if(document.fullscreenElement)return;
  FS.locked=false;try{if(navigator.keyboard&&navigator.keyboard.unlock)navigator.keyboard.unlock();}catch(e){P.log('pal:keyboardLock',e);}
});
G._wbFullScreen=FS;
// ── Hold ⌘: tab number badges (the app's TabShortcutHintMonitor) ──
// ⌘ held alone for 0.16 s shows "⌘1"…"⌘8" on the current session's first eight tabs and "⌘9" on
// its last, in the list on screen (the strip above, the sidebar's session list, or a group of the
// sidebar's Activity by priority, its rows of this session). Another modifier, another key (⌘1–9
// excepted), a click, leaving the window or hiding the page take them away. They appear and go
// without motion, and a row under the pointer hides its badge (as its Close shows).
var HINT_CSS='.dk-hint{position:absolute;right:6px;top:50%;transform:translateY(-50%);z-index:3;pointer-events:none;'+
  'font:600 10px/12px ui-rounded,var(--dk-font,-apple-system),system-ui,sans-serif;color:var(--wt-sec);padding:1.5px 4.5px;border-radius:999px;'+
  'background:color-mix(in srgb,var(--wt-chrome) 94%,transparent);box-shadow:inset 0 0 0 .5px color-mix(in srgb,var(--wt-border-solid) 85%,transparent);white-space:nowrap}'+
  '.dk-hint-host{position:relative}.dk-hint-host:hover>.dk-hint{display:none}';
var HOLD=(function(){
  var shown=false,timer=0,alone=false,obs=null;
  function number(i,n){return i<0||i>=n?0:i<8?i+1:i===n-1?9:0;}
  // [row, number] for the list on screen.
  function targets(){
    var s=P.currentSession(),out=[];if(!s||!P.isDesktopDocked())return out;
    var put=function(rows,mine){var n=rows.length;rows.forEach(function(r,i){var k=number(i,n);if(k&&(!mine||mine(r)))out.push([r,k]);});};
    if(!P.isSideStyle()){put([].slice.call(document.querySelectorAll('#nav-tabs .tab-cap')));return out;}
    if(!P.sidebarOpen())return out;
    var panel=document.getElementById('nav-panel');if(!panel)return out;
    if(panel.querySelector('.dk-act-row.side')){
      var group=[],flush=function(){put(group,function(r){var at=P.locateId(r.getAttribute('data-pane'));return !!at&&at.session&&at.session.id===s.id;});group=[];};
      [].forEach.call(panel.querySelectorAll('.dk-act-group.side,.dk-act-row.side'),function(el){if(el.classList.contains('dk-act-group'))flush();else group.push(el);});
      flush();return out;
    }
    var g=panel.querySelector('.nav-session-group[data-session="'+s.id+'"]');
    if(g&&!g.querySelector('.nav-session-rows.collapsed'))put([].slice.call(g.querySelectorAll('.nav-item')));
    return out;
  }
  function apply(){
    var want=shown?targets():[],keep=[];
    want.forEach(function(w){
      var r=w[0],h=r.querySelector(':scope>.dk-hint'),text='⌘'+w[1];
      if(!h){h=document.createElement('span');h.className='dk-hint';h.setAttribute('aria-hidden','true');r.appendChild(h);r.classList.add('dk-hint-host');}
      if(h.textContent!==text)h.textContent=text;
      keep.push(h);
    });
    [].forEach.call(document.querySelectorAll('.dk-hint'),function(h){if(keep.indexOf(h)<0){if(h.parentNode)h.parentNode.classList.remove('dk-hint-host');h.remove();}});
  }
  function show(){
    if(shown)return;shown=true;
    if(!document.getElementById('dk-hint-css')){var st=document.createElement('style');st.id='dk-hint-css';st.textContent=HINT_CSS;document.head.appendChild(st);}
    // The lists are drawn again on any change: the badges follow.
    if(!obs&&window.MutationObserver)obs=new MutationObserver(function(){if(shown)apply();});
    ['nav-panel','nav-tabs'].forEach(function(id){var el=document.getElementById(id);if(el&&obs)obs.observe(el,{childList:true,subtree:true});});
    apply();
  }
  function reset(){clearTimeout(timer);timer=0;if(!shown)return;shown=false;if(obs)obs.disconnect();apply();}
  function arm(){
    if(shown||timer)return;
    timer=setTimeout(function(){timer=0;if(alone)show();},160);
  }
  function key(e){
    if(!P.isDesktopDocked())return;
    // ⌘'s own events say it by their key (some senders leave metaKey unset on its keydown).
    var cmd=/^(Meta|OS)$/.test(e.key)?e.type==='keydown':e.metaKey;
    alone=cmd&&!e.ctrlKey&&!e.altKey&&!e.shiftKey;
    if(/^(Meta|Control|Alt|Shift|OS)$/.test(e.key)){if(alone)arm();else reset();return;}
    if(e.type==='keydown'&&!(alone&&/^(Digit|Numpad)[1-9]$/.test(e.code||'')))reset();
  }
  G.addEventListener('keydown',key,true);G.addEventListener('keyup',key,true);
  G.addEventListener('mousedown',function(e){if(e.button===0||e.button===2)reset();},true);
  G.addEventListener('blur',function(){alone=false;reset();});
  document.addEventListener('visibilitychange',function(){if(document.visibilityState!=='visible'){alone=false;reset();}});
  return {shown:function(){return shown;},list:function(){return [].map.call(document.querySelectorAll('.dk-hint'),function(h){var r=h.parentNode;return {tab:r.getAttribute('data-tab')||((P.locateId(r.getAttribute('data-pane'))||{}).tab||{}).id||'',hint:h.textContent};});}};
})();
G._wbHold=HOLD;
// A command from a binding made here.
function runBound(id){
  if(typeof id==='string'&&id.indexOf('chooseTab.')===0)return chooseTab(+id.slice(10));
  switch(id){
    case 'palette':return toggle();
    case 'largerFont':return P.setFontSize(1);
    case 'smallerFont':return P.setFontSize(-1);
    case 'resetFont':return P.setFontSize(0);
    case 'toggleTabStyle':return P.toggleTabStyle();
    case 'closePane':case 'closePaneOnly':return P.closePaneAsk(P.focusedPaneId());
    case 'findOlder':case 'findNewer':return P.findKey&&P.findKey(id==='findNewer');
    case 'goToAnything':return P.openSwitcher();
    case 'collapseSession':case 'expandSession':return foldCurrent(id==='collapseSession');
  }
  runRoot(id);
}
// Collapse Session folds the current session's rows (the sidebar's fold); Expand Session opens
// it again, and does nothing when it is open.
function foldCurrent(collapse){
  var s=P.currentSession();if(!s||!P.fold)return;
  var folded=!!P.collapsed()[s.id];if(!collapse&&!folded)return;
  P.fold(s.id,document.querySelector('#nav-panel [data-session="'+s.id+'"]'));
}
function recordKey(e){
  var r=KEYS.recording();if(!r)return false;
  var plain=!(e.metaKey||e.ctrlKey||e.altKey);
  // Return, ↑ and ↓ alone work the rows (Reset, Cancel), as in the app.
  if(plain&&(e.key==='Enter'||e.key==='ArrowUp'||e.key==='ArrowDown'))return false;
  e.preventDefault();e.stopPropagation();
  if(e.key==='Escape'){finishRecording();return true;}
  var s=KEYS.stroke(e);if(!s)return true;
  if(plain){r.msg='Use Command, Control or Option with a key.';r.conflict=null;render();return true;}
  if(BROWSER_KEYS.indexOf(s)>=0){r.msg=s+' '+T('is kept by the browser; a web page cannot use it.');r.conflict=null;render();return true;}
  var other=KEYS.owner(s,r.id);
  if(other){r.conflict={stroke:s,other:other};r.msg=s+' is '+T(KEYS.titles[other])+', from '+T(Object.prototype.hasOwnProperty.call(PR.get().shortcuts||{},other)?'Recorded here':'Default')+'.';render();return true;}
  KEYS.save(r.id,s);finishRecording();return true;
}
function finishRecording(){var r=KEYS.end();if(r&&r.back){setQuery(r.back.query);st.sel=r.back.sel;}else setQuery('');render();focusInput();}
function beginRecording(id,title){if(!KEYS.titles[id])return;KEYS.begin(id,title,{query:st.query,sel:st.sel});st.query='';input.value='';st.sel=0;render();focusInput();}
function recordingRows(){
  var r=KEYS.recording(),rows=[];
  if(r.conflict){
    var c=r.conflict;
    rows.push({id:'recording-use-'+r.id,t:'Use for '+T(r.title),v:1,d:'↩',stay:true,cv:false,run:function(){var u=Object.assign({},PR.get().shortcuts||{});u[c.other]='';if(c.stroke!==KEYS.defaults[r.id])u[r.id]=c.stroke;else delete u[r.id];PR.set({shortcuts:u});finishRecording();}});
    rows.push({id:'recording-cancel-conflict-'+r.id,t:'Cancel',d:'⎋',stay:true,cv:false,run:function(){r.conflict=null;r.msg='';render();}});
    rows[0].sub=r.msg+' '+T('Use it for %@ instead?').replace('%@',T(r.title));rows[0].subv=1;
    return rows;
  }
  if(Object.prototype.hasOwnProperty.call(PR.get().shortcuts||{},r.id))rows.push({id:'recording-reset-'+r.id,t:'Reset to Default Shortcut',d:'↩',stay:true,cv:false,run:function(){var u=Object.assign({},PR.get().shortcuts||{});delete u[r.id];PR.set({shortcuts:u});finishRecording();}});
  rows.push({id:'recording-cancel-'+r.id,t:'Cancel Shortcut Recording',d:'⎋',stay:true,cv:false,run:finishRecording});
  if(r.msg)rows[0].sub=r.msg;
  return rows;
}
// The app's labels (ShortcutStroke.label spells out Page Up / Page Down); a row only the Mac app
// can run is dimmed and cannot be chosen, and a key the browser keeps is dimmed in its row.
function keyText(k){return k.replace('⇞','Page Up').replace('⇟','Page Down');}
function shortcutRows(){
  var q=st.query.trim().toLowerCase(),rows=[];
  KEY_IDS.forEach(function(sec){sec[1].forEach(function(r){
    var title=T(r[1]);if(r[3]==='h'||q&&title.toLowerCase().indexOf(q)<0)return;
    var k=KEYS.of(r[0]),off=r[3]==='x';
    rows.push({id:'shortcut-'+r[0],t:r[1],d:k?keyText(k):'None',dv:!!k,sec:sec[0],stay:true,off:off,tip:off?'Only in the Fugue app':!off&&k&&BROWSER_KEYS.indexOf(k)>=0?k+' '+T('is kept by the browser; a web page cannot use it.'):null,
      kept:!off&&!!k&&BROWSER_KEYS.indexOf(k)>=0,run:function(){if(!off)beginRecording(r[0],r[1]);}});
  });});
  return rows;
}

// ── Relay to Agent… (the app's agentRelay page): sibling panes, then a split, then a new tab per
// agent, the handoff roles, and the packet to copy. The server builds the packet. ──
var HARNESSES=[['claude','Claude Code'],['codex','Codex'],['traex','TRAE'],['antigravity','Antigravity'],['cursor','Cursor']];
var ROLES=[['continueTask','Continue Task','Relay · Continue'],['implementPlan','Implement Plan','Plan → Code'],['reviewAndTest','Review & Verify','Code → Review'],['debugFailure','Diagnose & Fix','Debug → Fix']];
// The handoff role and the default target are the app's relay preferences (agentRelayPreferences,
// pushed as desktop preferences); a role chosen here is a web preference.
function relayRole(){var v=PR.get().relayRole||PR.device('relayRole');return ROLES.filter(function(r){return r[0]===v;})[0]||ROLES[0];}
function relayDefault(){var v=PR.get().relayTarget;return HARNESSES.filter(function(h){return h[0]===v;})[0]||HARNESSES[1];}
function installedAgents(){var t=P.tree(),l=t&&t.launch||[],out={};l.forEach(function(a){out[a.id==='agy'?'antigravity':a.id]=1;});return out;}
function harnessOf(meta){var a=meta&&meta.agent;if(a==='agy')a='antigravity';return HARNESSES.filter(function(h){return h[0]===a;})[0];}
function relayRows(pg){
  var at=P.locateId(pg.pane);if(!at)return [];
  var role=relayRole(),q=st.query,tok=q.split(' '),explicit=HARNESSES.filter(function(h){return h[0]===tok[0].toLowerCase()||(tok[0].toLowerCase()==='agy'&&h[0]==='antigravity')||(tok[0].toLowerCase()==='trae'&&h[0]==='traex');})[0];
  var note=explicit?tok.slice(1).join(' '):q,summary=note?'“'+note+'”':T(role[1]),badge=T(role[2]),rows=[];
  // AgentRelayHarness.suggestedTarget: the preferred target, or Claude / Codex when the source
  // already runs it.
  var cur=harnessOf(at.pane),pref=relayDefault(),suggested=cur!==pref?pref:cur===HARNESSES[0]?HARNESSES[1]:HARNESSES[0],have=installedAgents();
  // Every agent is listed, as in the app; one this Mac's server cannot start is refused with its name.
  function go(target,disp,sibling){return function(){P.api('POST',{action:'relay',pane:pg.pane,target:target,disposition:disp,sibling:sibling||'',role:role[0],instruction:note}).then(function(j){return P.refresh().then(function(){if(j&&j.pane)P.open(j.pane);else if(j&&j.focusPane){P.setFocused(j.focusPane);P.syncPaneStage();}});}).catch(function(e){
    if(e&&e.message==='agent'&&!have[target]){var h=HARNESSES.filter(function(x){return x[0]===target;})[0];return P.fail({message:T('%@ is not installed on this Mac.').replace('%@',h?h[1]:target)});}
    P.fail(e);});};}
  var siblings=at.tab.panes.filter(function(p){return p.id!==pg.pane&&typeof p.exited!=='number';});
  siblings.forEach(function(p){var h=harnessOf(p)||suggested;rows.push({id:'relay-sibling-'+p.id,t:T('Send Handoff to Sibling Pane (%@)').replace('%@',p.title||'Terminal'),v:1,d:badge,dv:1,sub:summary,subv:1,sec:'Sibling Pane',cv:false,run:go(h[0],'siblingPane',p.id)});});
  var order=[explicit||suggested].concat(HARNESSES.filter(function(h){return h!==(explicit||suggested);}));
  order.forEach(function(h,i){if(explicit&&!note&&h!==explicit)return;rows.push({id:'relay-split-'+h[0],t:T('Relay to %@ in Split Pane').replace('%@',h[1]),v:1,d:i===0&&!siblings.length?'↩':badge,dv:1,sub:summary,subv:1,sec:'Split Right',cv:false,run:go(h[0],'splitRight')});});
  order.forEach(function(h){if(explicit&&!note&&h!==explicit)return;rows.push({id:'relay-tab-'+h[0],t:T('Relay to %@ in New Tab').replace('%@',h[1]),v:1,d:badge,dv:1,sub:summary,subv:1,sec:'New Tab',cv:false,run:go(h[0],'newTab')});});
  // Multi-Agent Fusion: Return Findings to the relay partner (the server keeps the relays the
  // pages made), and Compare Claude Code & Codex Side-by-Side.
  var partner=relayPartner(pg.pane);
  if(partner)rows.push({id:'relay-return-partner',t:T('Return Findings to %@').replace('%@',partner.title),v:1,d:T('Relay Loop'),dv:1,sub:summary,subv:1,sec:'Multi-Agent Fusion',cv:false,run:function(){relayReturn(pg.pane,note);}});
  rows.push({id:'relay-parallel-compare',t:'Compare Claude Code & Codex Side-by-Side',d:badge,dv:1,sub:summary,subv:1,sec:'Multi-Agent Fusion',cv:false,run:function(){relayCompare(pg.pane,role[0],note);}});
  ROLES.forEach(function(r){rows.push({id:'relay-role-'+r[0],t:T('Role: %@').replace('%@',T(r[1])),v:1,d:(r===role?'✓ ':'')+T(r[2]),dv:1,sec:'Handoff Role',stay:true,cv:false,run:function(){PR.set({relayRole:r[0]});render();}});});
  rows.push({id:'relay-copy-packet',t:'Copy Handoff Packet (.fugue/relay/latest.md)',sub:P.displayPath(at.pane.path||''),subv:1,sec:'Export',cv:false,run:function(){P.api('POST',{action:'relay',pane:pg.pane,target:(explicit||suggested)[0],role:role[0],instruction:note,copy:true}).then(function(j){if(j&&j.markdown)P.copyText(j.markdown);}).catch(P.fail);}});
  return rows;
}

// The pane's relay partner (the tree's relays, as the app's relayPartnerPane): {id, title}.
function relayPartner(pane){var t=P.tree(),id=t&&t.relays&&t.relays[pane],m=id&&P.paneMeta(id);return m?{id:id,title:m.title||'Terminal'}:null;}
function relayAfter(j){return P.refresh().then(function(){if(j&&j.pane)P.open(j.pane);else if(j&&j.focusPane){P.setFocused(j.focusPane);P.syncPaneStage();}});}
function relayReturn(pane,note){P.api('POST',{action:'relayReturn',pane:pane,instruction:note||''}).then(relayAfter).catch(P.fail);}
// The second agent goes beside the first while a split of what is left of the source still fits
// (the app's canSplit or best fit), else into a new tab.
function relayCompare(pane,role,note){
  var r=P.paneRect(pane),min=P.minimumPaneSize(),w=r?(r.width-8)/2:0,cols=r&&(w-8)/2>=min.w,rows=r&&(r.height-8)/2>=min.h;
  P.api('POST',{action:'relayCompare',pane:pane,role:role,instruction:note||'',secondNewTab:!(cols||rows),secondDirection:cols?'right':'down'}).then(relayAfter).catch(P.fail);
}
// ── The Feishu items of the tab and pane header menus (owner pages: the tree's feishu) ──
function feishuAct(body){P.api('POST',body).then(function(){return P.refresh();}).catch(P.fail);}
G._wbPalettePages.tabExtra=function(t,target){
  var f=P.tree()&&P.tree().feishu;if(!f||!f.groups||!target)return [];
  // The app refreshes the bot's chats as the menu opens; they show the next time.
  P.api('POST',{action:'feishuChats'}).catch(function(e){P.log('feishu:chats',e);});
  var bound=f.groupBindings&&f.groupBindings[target],sub=[{label:T('New Group'),run:function(){feishuAct({action:'feishuNewGroup',pane:target});}}];
  var chats=(f.chats||[]).map(function(c){var on=!!bound&&bound.chat===c.id;return {label:c.name||c.id,checked:on,disabled:on,run:function(){feishuAct({action:'feishuBindGroup',pane:target,chat:c.id,name:c.name});}};});
  if(chats.length)sub=sub.concat(['-'],chats);
  var out=[{label:T('Bind to Feishu Group'),submenu:sub}];
  if(bound)out.push({label:T('Unbind from Feishu Group'),run:function(){feishuAct({action:'feishuUnbindGroup',chat:bound.chat});}});
  return out;
};
G._wbPalettePages.paneExtra=function(pane){
  var out=[],partner=relayPartner(pane),f=P.tree()&&P.tree().feishu,meta=P.paneMeta(pane)||{};
  if(partner){
    out.push({label:T('Return Findings to %@').replace('%@',partner.title),run:function(){relayReturn(pane,'');}});
    out.push({label:T('Focus Relay Partner (%@)').replace('%@',partner.title),run:function(){P.open(partner.id);}});
  }
  if(f&&f.stream){
    var topic=(f.topics||[]).indexOf(pane)>=0;
    if(meta.agent&&typeof meta.exited!=='number')out.push({label:topic?T('Sync Card to Feishu'):T('Bind & Stream to Feishu'),run:function(){feishuAct({action:'feishuSync',pane:pane});}});
    if(topic)out.push({label:T('Unbind from Feishu'),run:function(){feishuAct({action:'feishuUnbind',pane:pane});}});
  }
  return out;
};

// ── The sidebar session header's host items and the session capsule's window items (the app's
// group header and workspace header menus) ──
G._wbPalettePages.sessionExtra=function(s){
  var h=s&&s.host&&treeHosts().filter(function(x){return x.id===s.host;})[0];if(!h)return [];
  return [{label:T('New Session on')+' '+(h.name||T('Remote Host')),run:function(){hostAct({action:'newSession',host:h.id});}},
    {label:T('Edit Host…'),run:function(){hostDialog(h);}},
    {label:T('Disconnect Host'),run:function(){hostAct({action:'disconnectHost',id:h.id});}},
    {label:T('Remove Host'),run:function(){hostAct({action:'removeRemoteHost',id:h.id});}},'-'];
};
// A browser page cannot open or close windows of the app: shown as the app shows an item it cannot
// run, with the app's keys (the browser keeps both).
G._wbPalettePages.capsuleExtra=function(){
  return [{label:T('New Window'),keys:'⌘N',disabled:true},{label:T('Close Window'),keys:'⇧⌘W',disabled:true},'-'];
};
// ── Context menu symbols (WorkspaceContextMenu's SF Symbols, drawn small): the page's menus are
// decorated as they open; the terminal's own menu has none, the pane header's are in the accent. ──
var MI=(function(){
  function sq(d){return '<rect x="2.2" y="2.2" width="11.6" height="11.6" rx="2.4"/><path d="'+d+'"/>';}
  function win(d){return '<rect x="1.6" y="2.6" width="12.8" height="10.8" rx="2.2"/><path d="'+d+'"/>';}
  var I={
    plus:'<path d="M8 3v10M3 8h10"/>',
    pencil:'<path d="M3 13l.9-3.1 6.6-6.6a1.2 1.2 0 0 1 1.7 0l.5.5a1.2 1.2 0 0 1 0 1.7L6.1 12.1zM9.5 4.3l2.2 2.2"/>',
    xmark:'<path d="M4.2 4.2l7.6 7.6M11.8 4.2l-7.6 7.6"/>',
    xsq:sq('M5.8 5.8l4.4 4.4M10.2 5.8l-4.4 4.4'),
    xrect:win('M6.2 6.2l3.6 3.6M9.8 6.2l-3.6 3.6'),
    stack:'<mask id="mk-sbp"><rect width="17" height="16" style="fill:#fff;stroke:none"/><circle cx="3.8" cy="12.2" r="4.1" style="fill:#000;stroke:none"/></mask><g transform="scale(.94)"><g mask="url(#mk-sbp)"><path d="M7 1.5h6.4M5.6 3.8h9.2M5 9.2V7.6A1.6 1.6 0 0 1 6.6 6h7.8A1.6 1.6 0 0 1 16 7.6v5.4a1.6 1.6 0 0 1-1.6 1.6H8.6"/></g><path style="fill:currentColor;stroke:none" fill-rule="evenodd" d="M3.8 8.8a3.4 3.4 0 1 0 0 6.8a3.4 3.4 0 1 0 0-6.8zM3.15 10.5h1.3v1.05h1.05v1.3H4.45v1.05h-1.3v-1.05H2.1v-1.3h1.05z"/></g>',
    winPlus:'<rect x="1.4" y="2.4" width="11.4" height="9.6" rx="2"/><path d="M1.4 5.2h11.4M13 10.4v4.2M10.9 12.5h4.2"/>',
    swap:sq('M5 6.4h6l-1.6-1.6M11 9.6H5l1.6 1.6'),
    up:sq('M8 11V5M5.6 7.4L8 5l2.4 2.4'),down:sq('M8 5v6M5.6 8.6L8 11l2.4-2.4'),
    left:sq('M11 8H5M7.4 5.6L5 8l2.4 2.4'),right:sq('M5 8h6M8.6 5.6L11 8l-2.4 2.4'),
    mute:'<path d="M2.4 6.1h2.3L8 3.3v9.4L4.7 9.9H2.4zM2 2l12 12"/>',
    sound:'<path d="M2.4 6.1h2.3L8 3.3v9.4L4.7 9.9H2.4zM10.4 5.6a3.4 3.4 0 0 1 0 4.8M12.2 3.8a6 6 0 0 1 0 8.4"/>',
    link:'<path d="M6.9 9.1a2.6 2.6 0 0 0 3.7 0l2-2a2.6 2.6 0 0 0-3.7-3.7l-.8.8M9.1 6.9a2.6 2.6 0 0 0-3.7 0l-2 2a2.6 2.6 0 0 0 3.7 3.7l.8-.8"/>',
    pin:'<path d="M5.6 2.4h4.8M6.8 2.4v4L5 9.2h6L9.2 6.4v-4M8 9.2v4.4"/>',
    unpin:'<path d="M5.6 2.4h4.8M6.8 2.4v4L5 9.2h6L9.2 6.4v-4M8 9.2v4.4M2.4 2.4l11.2 11.2"/>',
    bubble:'<path d="M8 2.6c3.2 0 5.5 2 5.5 4.6S11.2 11.8 8 11.8c-.6 0-1.2-.1-1.7-.2L3.4 13l.8-2.4C3.2 9.8 2.5 8.6 2.5 7.2 2.5 4.6 4.8 2.6 8 2.6zM8 5v4.4M5.8 7.2h4.4"/>',
    globe:'<circle cx="8" cy="8" r="5.6"/><path d="M2.4 8h11.2M8 2.4c1.6 1.5 2.4 3.4 2.4 5.6S9.6 12.1 8 13.6C6.4 12.1 5.6 10.2 5.6 8S6.4 3.9 8 2.4"/>',
    globePlus:'<mask id="mk-gbp"><rect width="16" height="16" style="fill:#fff;stroke:none"/><circle cx="4" cy="12" r="4.1" style="fill:#000;stroke:none"/></mask><g mask="url(#mk-gbp)"><circle cx="9.2" cy="6.8" r="6.1"/><ellipse cx="9.2" cy="6.8" rx="2.6" ry="6.1"/><path d="M3.1 6.8h12.2M4.1 3.6h10.2M4.1 10h10.2"/></g><path style="fill:currentColor;stroke:none" fill-rule="evenodd" d="M4 8.6a3.4 3.4 0 1 0 0 6.8a3.4 3.4 0 1 0 0-6.8zM3.35 10.3h1.3v1.05h1.05v1.3H4.65v1.05h-1.3v-1.05H2.3v-1.3h1.05z"/>',
    laptop:'<rect x="3" y="3.6" width="10" height="7" rx="1.2"/><path d="M1.4 12.6h13.2"/>',
    menubar:win('M1.6 5.6h12.8'),sideL:win('M6 2.6v10.8'),sideR:win('M10 2.6v10.8'),
    grid:'<rect x="2" y="2" width="5" height="5" rx="1.2"/><rect x="9" y="2" width="5" height="5" rx="1.2"/><rect x="2" y="9" width="5" height="5" rx="1.2"/><rect x="9" y="9" width="5" height="5" rx="1.2"/>',
    split4:win('M8 2.6v10.8M1.6 8h12.8'),splitR:win('M8 2.6v10.8'),splitD:win('M1.6 8h12.8'),
    eye:'<path d="M1.6 8S4 3.6 8 3.6 14.4 8 14.4 8 12 12.4 8 12.4 1.6 8 1.6 8z"/><circle cx="8" cy="8" r="2"/>',
    cmd:'<path d="M6.2 6.2h3.6v3.6H6.2zM6.2 6.2V4.7a1.5 1.5 0 1 0-1.5 1.5h1.5M9.8 6.2V4.7a1.5 1.5 0 1 1 1.5 1.5H9.8M6.2 9.8v1.5a1.5 1.5 0 1 1-1.5-1.5h1.5M9.8 9.8v1.5a1.5 1.5 0 1 0 1.5-1.5H9.8"/>',
    float:'<rect x="1.6" y="5" width="9" height="8.2" rx="1.6"/><path d="M4.6 5V3.9a1.2 1.2 0 0 1 1.2-1.2h7.4a1.2 1.2 0 0 1 1.2 1.2v6a1.2 1.2 0 0 1-1.2 1.2h-2.6"/>',
    zoom:'<path d="M3 7V3h4M3 3l4.2 4.2M13 9v4H9M13 13L8.8 8.8"/>',restore:'<path d="M7.2 3v4.2H3M7.2 7.2L3 3M8.8 13V8.8H13M8.8 8.8L13 13"/>',
    dock:win('M4.6 10.8h6.8'),
    branch:'<path d="M8 13.6V8.2L3.6 3.8M8 8.2l4.4-4.4M3.6 6.6V3.8h2.8M12.4 6.6V3.8H9.6"/>',
    uturn:'<circle cx="8" cy="8" r="6"/><path d="M10.6 10.6V8.4a1.9 1.9 0 0 0-1.9-1.9H5.4M7 4.9L5.4 6.5 7 8.1"/>',
    scope:'<circle cx="8" cy="8" r="4.8"/><circle cx="8" cy="8" r="1.4"/><path d="M8 1.6v3M8 11.4v3M1.6 8h3M11.4 8h3"/>',
    plane:'<path d="M14 2L2.2 7.1l4.9 1.8L8.9 14 14 2zM7.1 8.9L14 2"/>',
    linkPlus:'<path d="M6.9 9.1a2.6 2.6 0 0 0 3.7 0l1.4-1.4M9.1 6.9a2.6 2.6 0 0 0-3.7 0l-2 2a2.6 2.6 0 0 0 3.7 3.7l.8-.8M12.4 1.8v4.2M10.3 3.9h4.2"/>',
    reset:'<path d="M3.2 8a4.8 4.8 0 1 0 1.5-3.5M3.4 2.4v2.8h2.8"/>',
    again:'<path d="M12.8 8a4.8 4.8 0 1 1-1.5-3.5M12.6 2.4v2.8H9.8"/>',
    bolt:'<path d="M9 1.6L4.2 9h3.6l-1 5.4L11.8 7H8.2zM2.4 2.4l11.2 11.2"/>',
    trash:'<path d="M2.8 4.4h10.4M6.4 4.4V3a.8.8 0 0 1 .8-.8h1.6a.8.8 0 0 1 .8.8v1.4M4.4 4.4l.6 8.4a1 1 0 0 0 1 .9h4a1 1 0 0 0 1-.9l.6-8.4"/>',
    copy:'<rect x="5.2" y="4.6" width="8.4" height="9.8" rx="1.8"/><path d="M10.8 4.6V3.4a1.8 1.8 0 0 0-1.8-1.8H4.2a1.8 1.8 0 0 0-1.8 1.8v6.6a1.8 1.8 0 0 0 1.8 1.8h1"/>'
  };
  var byLabel=null,prefixes=null;
  function L(k){return P.L(k);}
  function build(){
    byLabel={};
    [['dkMuteTab','mute'],['dkUnmuteTab','sound'],['dkCopyLink','link'],['dkMoveTabUp','up'],['dkMoveTabDown','down'],['dkMoveTabLeft','left'],
     ['dkMoveTabRight','right'],['dkClosePane','xmark'],['dkNewSession','stack'],['dkMoveSessionUp','up'],['dkMoveSessionDown','down'],['dkNewTab','plus'],
     ['dkNewSessionOnHost','globe'],['dkThisMac','laptop'],['dkAddRemoteHost','globePlus'],['dkAbove','menubar'],['dkLeftSide','sideL'],['dkRightSide','sideR'],
     ['dkComfortable','grid'],['dkCompact','split4'],['dkActivity','eye'],['dkCommandPalette','cmd'],['dkSplitRight','splitR'],['dkSplitDown','splitD'],
     ['dkFloatPane','float'],['dkDockPane','float'],['dkZoomPane','zoom'],['dkRestorePane','restore'],['dkMinimizeFloating','dock'],['dkRenamePane','pencil'],
     ['dkRelay','branch'],['dkResetTerminal','reset'],['dkChangeSession','swap']].forEach(function(x){byLabel[L(x[0])]=x[1];});
    [['Bind to Feishu Group','pin'],['New Group','bubble'],['Unbind from Feishu Group','unpin'],['Sync Card to Feishu','plane'],['Bind & Stream to Feishu','plane'],
     ['Unbind from Feishu','linkPlus'],['Edit Host…','pencil'],['Reconnect','again'],['Disconnect Host','bolt'],['Remove Host','trash'],['New Window','winPlus'],
     ['Close Window','xrect']].forEach(function(x){byLabel[T(x[0])]=x[1];});
    prefixes=[[T('Return Findings to %@').split('%@')[0],'uturn'],[T('Focus Relay Partner (%@)').split('%@')[0],'scope'],[T('New Session on')+' ','stack']];
  }
  function iconFor(label,kind){
    if(kind==='capsule'){if(label===L('dkRenameSession'))return 'pencil';if(label===L('dkCloseSession'))return 'xsq';}
    if(byLabel[label])return byLabel[label];
    for(var i=0;i<prefixes.length;i++){if(prefixes[i][0]&&label.indexOf(prefixes[i][0])===0)return prefixes[i][1];}
    return kind==='hosts'?'globe':null;
  }
  function decorate(menu){
    // A menu built with its own symbols (Deck mode's): only the symbol column's style.
    if(menu.querySelector('.mk-ico')){menu.classList.add('mk-icons');return;}
    if(!byLabel)build();
    var rows=[].slice.call(menu.querySelectorAll('.mk-item')),labels=rows.map(function(r){var l=r.querySelector('.mk-label');return l?l.textContent:'';});
    if(!rows.length||labels[0]===L('dkCopy'))return;
    var kind=labels[0]===L('dkRenamePane')?'pane':labels.indexOf(L('dkChangeSession'))>=0?'capsule':labels[0]===L('dkThisMac')?'hosts':'';
    var any=false,names=labels.map(function(l,i){var n=iconFor(l,kind);if(kind==='hosts'&&i===0)n='laptop';if(n)any=true;return n;});
    if(!any)return;
    // The menu was placed (laid out) before it grows by the symbol column: read its width now,
    // while that is free, and keep it on screen without a second layout.
    var w0=menu.offsetWidth,left=parseFloat(menu.style.left)||0,vw=window.innerWidth||0;
    menu.classList.add('mk-icons');if(kind==='pane')menu.classList.add('mk-accent');
    rows.forEach(function(r,i){
      var lab=r.querySelector('.mk-label');if(!lab)return;
      r.insertBefore(names[i]?svgEl(names[i]):el('span','mk-ic'),lab);
    });
    if(left+w0+20>vw-4)menu.style.left=Math.max(4,Math.round(vw-4-w0-20))+'px';
  }
  var parsed={};
  function svgEl(n){
    if(!parsed[n]){var t=document.createElement('span');t.innerHTML='<svg class="mk-ic" data-icon="'+n+'" viewBox="0 0 16 16" aria-hidden="true">'+I[n]+'</svg>';parsed[n]=t.firstChild;}
    return parsed[n].cloneNode(true);
  }
  var css='.mk-menu.mk-icons .mk-ic{flex:0 0 14px;width:14px;height:14px;margin:0 6px 0 -2px}'+
    '.mk-menu svg.mk-ic{fill:none;stroke:currentColor;stroke-width:1.15;stroke-linecap:round;stroke-linejoin:round}'+
    '.mk-menu.mk-accent .mk-item:not(.hl) svg.mk-ic{color:var(--mk-accent,#0a82ff)}';
  if(typeof MutationObserver==='function'&&document.body){
    var style=el('style');style.id='mk-icon-style';style.textContent=css;document.head.appendChild(style);
    new MutationObserver(function(list){list.forEach(function(m){[].forEach.call(m.addedNodes,function(n){
      if(n.nodeType===1&&n.classList.contains('mk-menu')){try{decorate(n);}catch(e){P.log('menu:icons',e);}}});});}).observe(document.body,{childList:true});
  }
  return {decorate:decorate,icons:I,svg:svgEl,iconFor:function(l,k){if(!byLabel)build();return iconFor(l,k);}};
})();

// ── The phone's action sheets, palette pages and Activity list (index.html's phoneMore) ──
// A long press on a tab row or a pane chip, the session's ⋯ and the title bar's ⋯ open action
// sheets with the desktop menus' items; the items run the same nav actions. Pages that need a list
// or typing (Go to Directory, Relay to Agent, Remote Hosts) are this palette's own pages, drawn as a
// phone sheet (st.phone). The tabs sheet's Activity switch lists the panes reporting activity, by
// priority or by session, as the desktop's ⌘. does.
var PH_CSS=[
'#ph-menu{display:none;position:fixed;inset:0;z-index:250;align-items:flex-end;justify-content:center;background:rgba(0,0,0,.42);font:16px -apple-system,BlinkMacSystemFont,sans-serif;color:var(--wt-fg)}',
'#ph-menu.show{display:flex}',
'@keyframes ph-up{from{transform:translate3d(0,100%,0)}}',
'.pm-box{width:100%;max-height:82vh;overflow-y:auto;-webkit-overflow-scrolling:touch;overscroll-behavior:contain;padding:6px 10px max(10px,env(safe-area-inset-bottom));border-radius:14px 14px 0 0;background:var(--wt-surf);box-shadow:0 -8px 30px rgba(0,0,0,.4);animation:ph-up .24s var(--wt-spring)}',
'.pm-box.sub{animation:none}',
'.pm-title{display:flex;align-items:center;gap:6px;min-height:40px;padding:0 8px;color:var(--wt-ter);font-size:13px;justify-content:center}',
'.pm-title span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'.pm-box button{display:flex;align-items:center;gap:8px;width:100%;height:48px;padding:0 14px;border:0;border-radius:10px;background:none;color:inherit;font:inherit;text-align:left;touch-action:manipulation;-webkit-tap-highlight-color:transparent}',
'.pm-box button:active{background:var(--wt-hover)}',
'.pm-box button.danger{color:var(--wt-err)}',
'.pm-box button:disabled{opacity:.4}',
'.pm-box button.pm-gap{margin-top:7px;position:relative}',
'.pm-box button.pm-gap::before{content:"";position:absolute;top:-4px;left:14px;right:14px;height:.5px;background:rgba(var(--wt-fg-rgb),.14)}',
'.pm-l{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'.pm-d{flex:none;color:var(--wt-ter)}',
'.pm-sec{padding:12px 14px 4px;color:var(--wt-ter);font:600 11px/1 -apple-system,BlinkMacSystemFont,sans-serif;letter-spacing:.05em;text-transform:uppercase}',
'.pm-box .pm-title button{position:absolute;left:10px;width:auto;height:36px;padding:0 10px;color:var(--wt-accent);font-size:20px}',
'.pm-title{position:relative}.pm-title.none{min-height:8px}',
'.pm-box button.pm-x{display:block;margin-top:6px;background:var(--wt-raised);text-align:center;font-weight:600}',
// The palette's pages on a phone.
'#ph-page{display:none;position:fixed;inset:0;z-index:255;background:rgba(0,0,0,.42);font:16px -apple-system,BlinkMacSystemFont,sans-serif;color:var(--wt-fg)}',
'#ph-page.show{display:block}',
'#ph-page .pp-box{position:absolute;left:0;right:0;bottom:var(--keyboard-inset,0px);top:calc(env(safe-area-inset-top) + 44px);display:flex;flex-direction:column;border-radius:14px 14px 0 0;background:var(--wt-surf);box-shadow:0 -8px 30px rgba(0,0,0,.4);animation:ph-up .24s var(--wt-spring)}',
'#ph-page .pp-head{flex:none;display:flex;align-items:center;gap:8px;height:48px;padding:0 8px}',
'#ph-page .pp-head button{flex:none;min-width:64px;height:36px;border:0;background:none;color:var(--wt-accent);font:inherit;text-align:left;padding:0 8px}',
'#ph-page .pp-title{flex:1;min-width:0;text-align:center;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'#ph-page .pp-field{flex:none;padding:0 12px 8px}',
'#ph-page .pp-field input{width:100%;height:40px;padding:0 12px;border:0;border-radius:10px;background:var(--wt-raised);color:var(--wt-fg);font:16px -apple-system,BlinkMacSystemFont,sans-serif;outline:none}',
'#ph-page .pp-list{flex:1;min-height:0;overflow-y:auto;-webkit-overflow-scrolling:touch;overscroll-behavior:contain;padding:0 8px max(12px,env(safe-area-inset-bottom))}',
'#ph-page .pp-sec{padding:12px 8px 4px;color:var(--wt-ter);font:600 11px/1 -apple-system,BlinkMacSystemFont,sans-serif;letter-spacing:.05em;text-transform:uppercase}',
'#ph-page .pp-row{display:flex;align-items:center;gap:10px;min-height:48px;padding:4px 8px;border-radius:10px;-webkit-tap-highlight-color:transparent}',
'#ph-page .pp-row:active{background:var(--wt-hover)}',
'#ph-page .pp-row>svg{flex:none;width:16px;height:16px;color:var(--wt-sec)}',
'#ph-page .pp-row>svg *{fill:none;stroke:currentColor;stroke-width:1.3;stroke-linecap:round;stroke-linejoin:round}',
'#ph-page .pp-tt{flex:1;min-width:0}',
'#ph-page .pp-t{display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'#ph-page .pp-sub{display:block;margin-top:2px;color:var(--wt-ter);font-size:12px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'#ph-page .pp-d{flex:none;max-width:40%;color:var(--wt-ter);font-size:13px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'#ph-page .pp-in{flex:none;width:40px;height:40px;margin-right:-6px;border:0;border-radius:10px;background:var(--wt-raised);color:var(--wt-accent);font-size:18px}',
'#ph-page .pp-empty{padding:28px 16px;text-align:center;color:var(--wt-ter);font-size:14px}',
// The tabs sheet's Activity list.
'@media (orientation:landscape) and (max-height:500px){',
'  .pm-box{max-width:560px;max-height:calc(100% - 8px)}.pm-box button{height:42px}',
'  #ph-page .pp-box{top:8px;left:max(8px,calc(50% - 320px));right:max(8px,calc(50% - 320px))}',
'}'
].join('\n');
function phCss(){if(!document.getElementById('ph-style')){var s=el('style');s.id='ph-style';s.textContent=PH_CSS;document.head.appendChild(s);}}
// A long press (or a right click) on a node of the palette's own (the Activity rows).
function phHold(node,fn){
  var t=0,x=0,y=0,fired=0;
  node.addEventListener('touchstart',function(e){clearTimeout(t);fired=0;if(e.touches.length!==1)return;x=e.touches[0].clientX;y=e.touches[0].clientY;
    t=setTimeout(function(){fired=1;try{if(navigator.vibrate)navigator.vibrate(8);}catch(_e){}fn();},500);},{passive:true});
  node.addEventListener('touchmove',function(e){if(Math.hypot(e.touches[0].clientX-x,e.touches[0].clientY-y)>8)clearTimeout(t);},{passive:true});
  node.addEventListener('touchend',function(e){clearTimeout(t);if(fired&&e.cancelable)e.preventDefault();},{passive:false});
  node.addEventListener('click',function(e){if(fired){fired=0;e.stopImmediatePropagation();e.preventDefault();}},true);
  node.addEventListener('contextmenu',function(e){e.preventDefault();fired=1;fn();});
}
// ── The action sheet: items {label, run, submenu (items or a function), danger, disabled, hidden,
// checked, d (detail), sec (a heading before it)} and '-' (a gap). A submenu has a way back. ──
var pmStack=[];
function pmShow(title,items,sub){
  phCss();
  var m=document.getElementById('ph-menu');
  if(!m){m=el('div');m.id='ph-menu';m.setAttribute('role','dialog');m.onclick=function(e){if(e.target===m)pmClose();};document.body.appendChild(m);}
  if(!sub)pmStack=[];
  pmStack.push({title:title,items:items});
  m.textContent='';
  var box=el('div','pm-box'+(sub?' sub':'')),head=el('div','pm-title');
  if(pmStack.length>1){
    var bk=el('button',null,'‹');bk.type='button';bk.setAttribute('aria-label',G._wbT('backBtn','返回'));
    bk.onclick=function(){pmStack.pop();var top=pmStack.pop();pmShow(top.title,top.items,true);};head.appendChild(bk);
  }
  head.appendChild(el('span',null,title));if(!title&&pmStack.length<2)head.classList.add('none');box.appendChild(head);
  var gap=false;
  (typeof items==='function'?items():items).forEach(function(it){
    if(it==='-'){gap=box.children.length>1;return;}
    if(!it||it.hidden)return;
    if(it.sec){box.appendChild(el('div','pm-sec',it.sec));gap=false;}
    var b=el('button',(it.danger?'danger':'')+(gap?' pm-gap':''));gap=false;b.type='button';b.disabled=!!it.disabled;
    b.appendChild(el('span','pm-l',it.label));
    if(it.d)b.appendChild(el('span','pm-d',it.d));
    if(it.checked)b.appendChild(el('span','pm-d','✓'));
    if(it.submenu)b.appendChild(el('span','pm-d','›'));
    b.onclick=function(){if(it.submenu){pmShow(it.label,it.submenu,true);return;}pmClose();try{it.run();}catch(e){P.log('phone:menu',e);}};
    box.appendChild(b);
  });
  var x=el('button','pm-x',G._wbT('cancelBtn','取消'));x.type='button';x.onclick=pmClose;box.appendChild(x);
  m.appendChild(box);m.classList.add('show');
}
function pmClose(){var m=document.getElementById('ph-menu');if(m)m.classList.remove('show');pmStack=[];}
function phRefresh(){return P.refresh();}
function phPost(body){P.api('POST',body).then(phRefresh).catch(P.fail);}
// Rename with the system's text prompt (what the phone's tab and session renames already use).
function phRename(kind,id,current){
  var title=kind==='pane'?P.L('dkRenamePane').replace('…',''):P.L(kind==='tab'?'dkRenameTabTitle':'dkRenameSessionTitle');
  var name=window.prompt(title,current||'');
  if(name===null)return;
  name=name.replace(/[\u0000-\u001f\u007f]/g,'').trim().slice(0,128);
  if(kind==='session'&&!name)return;
  var body={action:kind==='tab'?'renameTab':kind==='session'?'renameSession':'renamePane',name:name};body[kind]=id;
  phPost(body);
}
function phSplit(pane,direction){
  P.api('POST',{action:'splitPane',pane:pane,direction:direction}).then(function(j){return P.refresh().then(function(){if(j&&j.focusPane)P.open(j.focusPane);});}).catch(P.fail);
}
function phDirSeed(path){var d=path||'/';return d==='/'?'/':d.replace(/\/+$/,'')+'/';}
// A pane's actions (the desktop's pane header menu and the palette's pane rows). The pane on screen
// also gets the ones that act on the terminal in this page: find, prompts, clear and reset.
function phPaneItems(pid){
  var at=P.locateId(pid);if(!at)return [];
  var t=at.tab,s=at.session,meta=at.pane,lay=P.layerOf(pid),n=t.panes.length,z=t.zoomed===pid;
  var screen=pid===P.focusedPaneId()&&!!P.entry(pid),exited=typeof meta.exited==='number',total=P.tabCountAll();
  var dests=s.tabs.filter(function(x){return x.id!==t.id;}).map(function(x){return {label:x.title,run:function(){movePaneTo(pid,x.id);}};});
  return [
    screen?{label:T('Find…'),run:function(){if(G._wbOpenTextSheet)G._wbOpenTextSheet();}}:null,
    screen&&!exited?{label:T('Jump to Previous Prompt'),run:function(){jumpToPrompt(-1);}}:null,
    screen&&!exited?{label:T('Jump to Next Prompt'),run:function(){jumpToPrompt(1);}}:null,
    '-',
    {label:P.L('dkRenamePane'),run:function(){phRename('pane',pid,meta.title||'');}},
    exited?null:{label:T('Go to Directory…'),run:function(){phPage({id:'goToDirectory',pane:pid,session:s.id},phDirSeed(meta.path));}},
    exited?null:{label:P.L('dkRelay'),run:function(){phPage({id:'relay',pane:pid});}}
  ].concat(G._wbPalettePages.paneExtra(pid),[
    '-',
    {label:P.L('dkSplitRight'),run:function(){phSplit(pid,'right');}},
    {label:P.L('dkSplitDown'),run:function(){phSplit(pid,'down');}},
    {label:lay?P.L('dkDockPane'):P.L('dkFloatPane'),disabled:!lay&&P.tiledCount(t)<2,run:function(){phPost(lay?{action:'dockPane',pane:pid}:{action:'floatPane',pane:pid});}},
    {label:z?P.L('dkRestorePane'):P.L('dkZoomPane'),checked:z,disabled:!z&&n<2,run:function(){phPost({action:'zoomPane',pane:pid,enabled:!z});}},
    {label:T('Move Pane to New Tab'),hidden:n<2,run:function(){movePaneTo(pid,null);}},
    {label:T('Move Pane to Tab…').replace('…',''),hidden:!dests.length,submenu:dests},
    '-',
    screen?{label:T('Clear Terminal'),run:function(){P.withTerm(pid,function(x){x.clear();});}}:null,
    screen?{label:P.L('dkResetTerminal'),run:function(){P.resetTerminal(pid);}}:null,
    {label:P.L('dkCopyLink'),hidden:!(P.tree()&&P.tree().webShellLink),run:function(){P.copyWebShellLink(pid);}},
    {label:T('Close Other Panes'),hidden:n<2,danger:1,run:function(){P.closeTarget({action:'closeOtherPanes',pane:pid},G._wbT('closeOtherPanesConfirm','Close the other panes in this tab?'));}},
    {label:P.L('dkClosePane'),danger:1,disabled:n<2&&total<2,run:function(){P.closePaneAsk(pid);}}
  ]);
}
// A tab's actions (the desktop's tab menu), then its panes': one pane's inline under its name, a
// split tab's as one row per pane.
function phTabItems(t,s){
  var tree=P.tree(),target=P.tabTarget(t),i=s.tabs.indexOf(t);
  var to=tree.sessions.filter(function(x){return x.id!==s.id;}).map(function(x){return {label:x.name,run:function(){P.moveTab({action:'moveTab',tab:t.id,session:x.id});}};});
  to.push({label:P.L('dkNewSession'),disabled:s.tabs.length<2,run:function(){P.moveTab({action:'moveTab',tab:t.id,newSession:true});}});
  var panes=t.panes.map(function(p){return {label:p.title||'Terminal',d:p.id===target?'●':'',submenu:function(){return phPaneItems(p.id);}};});
  if(panes.length)panes[0].sec=T('Panes');
  return [
    {label:P.L('dkRenameTab'),run:function(){phRename('tab',t.id,t.labelled?t.title:'');}},
    {label:P.L('dkSplitRight'),run:function(){phSplit(target,'right');}},
    {label:P.L('dkSplitDown'),run:function(){phSplit(target,'down');}},
    {label:P.L('dkCopyLink'),hidden:!tree.webShellLink,run:function(){P.copyWebShellLink(target);}},
    {label:t.muted?P.L('dkUnmuteTab'):P.L('dkMuteTab'),run:function(){phPost({action:'muteTab',tab:t.id,muted:!t.muted});}}
  ].concat(G._wbPalettePages.tabExtra(t,target),[
    '-',
    {label:P.L('dkMoveTabUp'),disabled:i<1,run:function(){P.moveTab({action:'moveTab',tab:t.id,index:i-1});}},
    {label:P.L('dkMoveTabDown'),disabled:i<0||i>=s.tabs.length-1,run:function(){P.moveTab({action:'moveTab',tab:t.id,index:i+1});}},
    {label:P.L('dkMoveTabTo'),submenu:to},
    '-',
    {label:T('Close Other Tabs'),hidden:s.tabs.length<2,danger:1,run:function(){P.closeTarget({action:'closeOtherTabs',tab:t.id},T('Did you mean to close the other tabs?'));}},
    {label:P.L('dkClosePane'),hidden:t.panes.length<2,danger:1,run:function(){P.closePaneAsk(target);}},
    {label:P.L('dkCloseTab'),danger:1,disabled:P.tabCountAll()<2,run:function(){P.closeTabAsk(t);}}
  ],panes);
}
// A session's actions (the desktop's session header menu); a remote host's session also has the
// host's (the sidebar's host header menu).
function phSessionItems(s){
  var tree=P.tree(),i=tree.sessions.indexOf(s),n=tree.sessions.length,h=s.host&&treeHosts().filter(function(x){return x.id===s.host;})[0];
  return [
    {label:P.L('dkNewTabInSession'),run:function(){P.newTabNow(s);}},
    {label:G._wbT('launchTitle','新建标签页…'),run:function(){P.launchSheet('newTab',s);}},
    {label:P.L('dkRenameSession'),run:function(){phRename('session',s.id,s.name);}},
    '-',
    {label:P.L('dkMoveSessionUp'),disabled:i<1,run:function(){phPost({action:'moveSession',session:s.id,index:i-1});}},
    {label:P.L('dkMoveSessionDown'),disabled:i<0||i>=n-1,run:function(){phPost({action:'moveSession',session:s.id,index:i+1});}},
    h?{label:h.name,d:hostStatus(h),submenu:function(){return hostMenuItems(h,true);}}:null,
    '-',
    {label:P.L('dkCloseSession'),danger:1,disabled:n<2,run:function(){P.closeSessionAsk(s);}}
  ];
}
// ── The palette's pages as a phone sheet: a field (the page's query) over its rows ──
var pg=null,pgStack=[];
function phPageEnsure(){
  if(pg)return;
  phCss();
  var root=el('div');root.id='ph-page';root.setAttribute('role','dialog');
  var box=el('div','pp-box'),head=el('div','pp-head'),back=el('button');back.type='button';
  var title=el('div','pp-title'),spacer=el('button');spacer.type='button';spacer.style.visibility='hidden';
  head.appendChild(back);head.appendChild(title);head.appendChild(spacer);
  var field=el('div','pp-field'),input=el('input');input.type='text';input.autocomplete='off';input.spellcheck=false;input.setAttribute('autocapitalize','off');
  field.appendChild(input);
  var list=el('div','pp-list');
  box.appendChild(head);box.appendChild(field);box.appendChild(list);root.appendChild(box);document.body.appendChild(root);
  root.addEventListener('click',function(e){if(e.target===root)close(false);});
  back.onclick=function(){
    if(!pgStack.length){close(false);return;}
    var top=pgStack.pop();st.page=top.page;st.query=top.query;input.value=top.query;st.dirs=null;
    if(st.page.id==='goToDirectory')loadDirs();
    render();
  };
  input.addEventListener('input',function(){
    st.query=input.value;
    if(st.page&&st.page.id==='goToDirectory')loadDirs();
    if(st.page&&st.page.id==='addRemoteHost')adding.error=null;
    render();list.scrollTop=0;
  });
  input.addEventListener('keydown',function(e){
    e.stopPropagation();
    if(e.isComposing||e.keyCode===229)return;
    if(e.key==='Enter'){e.preventDefault();var i=st.rows.map(function(r){return r.d==='↩';}).indexOf(true);activate(i>=0?i:0);}
    else if(e.key==='Escape'){e.preventDefault();back.onclick();}
  });
  pg={root:root,title:title,back:back,field:field,input:input,list:list};
}
function phPage(page,query){
  pmClose();phPageEnsure();
  st.phone=true;st.open=true;st.page=page;st.ret=null;st.query=query||'';st.sel=-1;st.dirs=null;pgStack=[];
  pg.input.value=st.query;
  if(page.id==='goToDirectory')loadDirs();
  if(HOST_PAGES[page.id]){adding.error=null;loadHosts();}
  render();
  pg.root.classList.add('show');pg.list.scrollTop=0;
  // Typing is the point of these pages; the others are lists to tap.
  if(page.id==='addRemoteHost'||page.id==='rename')setTimeout(function(){try{pg.input.focus();}catch(_e){}},0);
  return true;
}
function phPageRender(){
  var info=pageInfo();
  st.rows=headingOnce(info.rows);st.empty=info.empty;
  pg.title.textContent=info.chip?(info.chipv?info.chip:T(info.chip)):'';
  var ph=info.phv?info.ph:T(info.ph||'');pg.input.placeholder=ph;pg.field.style.display=info.ph?'':'none';
  pg.back.textContent=pgStack.length?'‹ '+T('Back'):T('Cancel');
  var list=pg.list;list.textContent='';
  st.rows.forEach(function(r,i){
    if(r.sec)list.appendChild(el('div','pp-sec',T(r.sec)));
    var row=el('div','pp-row');row.setAttribute('role','button');row.setAttribute('data-i',i);
    if(r.icon&&SVG[r.icon])row.insertAdjacentHTML('beforeend',SVG[r.icon]);
    var tt=el('div','pp-tt');tt.appendChild(el('span','pp-t',r.v?r.t:T(r.t)));
    if(r.sub)tt.appendChild(el('span','pp-sub',r.subv?r.sub:T(r.sub)));
    row.appendChild(tt);
    if(r.d&&r.d!=='↩')row.appendChild(el('span','pp-d',r.dv?r.d:T(r.d)));
    if(r.ck)row.appendChild(el('span','pp-d','✓'));
    // A folder: the row opens a tab there (the desktop's ↩); › goes into it (the desktop's Tab).
    if(r.comp){var into=el('button','pp-in','›');into.type='button';into.setAttribute('aria-label',T('Open'));
      into.onclick=function(e){e.stopPropagation();st.query=r.comp;pg.input.value=r.comp;loadDirs();render();};row.appendChild(into);}
    else if(r.stay&&r.cv!==false)row.appendChild(el('span','pp-d','›'));
    row.onclick=function(){activate(i);};
    list.appendChild(row);
  });
  if(!st.rows.length)list.appendChild(el('div','pp-empty',T(st.empty)));
}
// ── The tabs sheet's Activity list (the desktop's ⌘.: by priority, or by session) ──
function phActivity(panel){
  var W=G._wbList,by=PR.device('actGroup')==='session'?'session':'priority';
  var seg=el('div','ph-act-g');
  [['priority','Show Activity by Priority','By Priority'],['session','Show Activity by Session','By Session']].forEach(function(g){
    var b=el('button',g[0]===by?'on':'',T(g[2]));b.type='button';b.setAttribute('aria-label',T(g[1]));b.setAttribute('data-by',g[0]);seg.appendChild(b);
  });
  panel.appendChild(seg);
  // The sheet's search filters it too (the desktop's activity filter: title or session).
  var q=document.querySelector('#nav-psearch input'),groups=P.activityEntries(q?q.value:'');
  if(by==='session'){
    var rows=[];groups.forEach(function(g){rows=rows.concat(g.rows);});
    groups=P.tree().sessions.map(function(s){return {label:s.name,rows:rows.filter(function(r){return r.session.id===s.id&&!r.tab.muted;})};}).filter(function(g){return g.rows.length;});
  }
  if(!groups.length)panel.appendChild(el('div','dw-aempty',P.L(q&&q.value.trim()?'dkNoMatching':'dkNoActivity')));
  groups.forEach(function(g){
    var head=el('div','dw-agroup');head.setAttribute('data-group',g.label);head.appendChild(el('span',null,g.label));panel.appendChild(head);
    g.rows.forEach(function(r){
      var p=r.pane;panel.appendChild(W.row({pane:p.id,icon:p.icon,title:r.title,since:p.since,unseen:p.unseen,state:p.working?'working':p.activity||r.group,note:W.where(p.path,r.session.host)||r.session.name,todos:p.todos}));
    });
  });
}
G._wbPhone={
  tab:function(t,s){pmShow(t.title,phTabItems(t,s));},
  session:function(s){pmShow(s.name,phSessionItems(s));},
  pane:function(id){var at=P.locateId(id);if(at)pmShow(at.pane.title||at.tab.title,phPaneItems(id));},
  // The title bar's ⋯: the pane on screen, then its tab and session; Settings last (Agents mode's
  // ⋯ ends with it too), also when no pane is on screen.
  screen:function(){
    var at=P.locate(),settings={label:T('Settings'),run:function(){if(G._wbOpenSettings)G._wbOpenSettings();}};
    if(!at){pmShow(T('Settings'),[settings]);return;}
    var title=at.tab.title+(at.tab.panes.length>1&&at.pane.title!==at.tab.title?' · '+at.pane.title:'');
    pmShow(title,phPaneItems(at.pane.id).concat(['-',
      {label:T('Tab')+' · '+at.tab.title,submenu:function(){return phTabItems(at.tab,at.session);}},
      {label:T('Session')+' · '+at.session.name,submenu:function(){return phSessionItems(at.session);}},'-',settings]));
  },
  // The tabs sheet's launch step: the shell, then the agents installed where the session runs.
  launch:function(panel,c){
    var old=panel.querySelector('.ph-launch');if(old)old.parentNode.removeChild(old);
    var box=el('div','ph-launch'),h=el('div','ph-head l'),bk=el('button',null,'‹');bk.type='button';bk.setAttribute('aria-label',G._wbT('backBtn','返回'));
    bk.onclick=function(e){e.stopPropagation();P.launchBack();};h.appendChild(bk);
    h.appendChild(el('span',null,c.title+G._wbT('launchSuffix',' · 启动')));box.appendChild(h);
    P.launchList(c.session).forEach(function(o){
      var row=G._wbList.row({icon:o.icon,title:o.title,pin:o.yolo?el('span','dp-st',G._wbT('skipConfirm','跳过权限确认')):null});
      row.onclick=function(){var body={action:c.action,launch:o.id};if(c.session)body.session=c.session;P.act(body);};
      box.appendChild(row);
    });
    panel.appendChild(box);
  },
  activity:phActivity,menu:pmShow,page:phPage,
  state:function(){var m=document.getElementById('ph-menu');return {menu:!!m&&m.classList.contains('show')?Array.prototype.map.call(m.querySelectorAll('.pm-box>button:not(.pm-x)'),function(b){return b.querySelector('.pm-l').textContent;}):null,
    page:st.phone?{id:st.page&&st.page.id,title:pg.title.textContent,rows:st.rows.map(function(r){return r.v?r.t:T(r.t);})}:null};}
};

// ── Look: the motion of the app's lists, the attention bounce, and the server-lost alert ──
// Desktop references: WorkspaceView.swift (the tab strip's and the sidebar's
// `.animation(layoutAnimation, value: tab ids)`, `listSwap`, `activityGlide`, TabPill's bounce),
// AppDelegate+Server.swift (presentServerUnavailable).
(function(){
var LOOK_CSS=[
'.lk-ghost{position:absolute!important;margin:0!important;pointer-events:none!important;z-index:3}',
'.lk-swap{position:absolute;overflow:hidden;pointer-events:none;z-index:4}',
'#lk-lost{position:fixed;inset:0;z-index:900;display:flex;align-items:center;justify-content:center;background:transparent}',
'#lk-lost .lk-alert{width:260px;box-sizing:border-box;padding:20px 16px 16px;border-radius:24px;text-align:center;color:var(--wt-fg);',
'  font:11px/1.35 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;background:rgba(var(--dk-mat,236,236,238),.97);',
'  -webkit-backdrop-filter:blur(30px) saturate(1.6);backdrop-filter:blur(30px) saturate(1.6);',
'  box-shadow:0 0 0 .5px rgba(0,0,0,.18),inset 0 0 0 .5px rgba(255,255,255,.45),0 18px 50px rgba(0,0,0,.28);--dk-mat:236,236,238}',
'html[data-appearance=dark] #lk-lost .lk-alert{--dk-mat:44,44,46;box-shadow:0 0 0 .5px rgba(0,0,0,.6),inset 0 0 0 .5px rgba(255,255,255,.14),0 18px 50px rgba(0,0,0,.5)}',
'#lk-lost .lk-icon{position:relative;width:64px;height:64px;margin:0 auto 10px}',
'#lk-lost .lk-icon>svg:first-child{width:64px;height:64px;display:block}',
'#lk-lost .lk-badge{position:absolute;right:-2px;bottom:-2px;width:28px;height:26px}',
'#lk-lost h2{margin:0 0 6px;font:700 13px/1.3 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif}',
'#lk-lost p{margin:0 0 14px;color:rgba(var(--wt-fg-rgb),.85)}',
'#lk-lost .lk-btns{display:flex;gap:8px}',
'#lk-lost button{flex:1 1 0;height:28px;border:0;border-radius:14px;font:500 13px -apple-system,BlinkMacSystemFont,sans-serif;cursor:default;',
'  background:rgba(var(--wt-fg-rgb),.1);color:var(--wt-fg)}',
'#lk-lost button.lk-default{background:var(--wt-accent);color:var(--wt-accent-fg,#fff)}',
'#lk-lost button:focus-visible{outline:2px solid rgba(var(--wt-accent-rgb),.5);outline-offset:1px}',
// A tab of two or three panes stacks their icons (ProgramIconStackGeometry): an 18 pt tile in the
// sidebar (slots 20 / 24 / 29 pt, the second 5.5 or 6 pt in, the third 11), 22 pt in the tab strip
// (24 / 28 / 35 pt, 6 or 6.5 and 12.5 pt in); the first leans 5°, the others shrink (base CSS).
'body.nav.desktop-workspace #nav-panel .nav-row .nav-icon-stack.n2,body.nav.desktop-workspace .dk-act-row.side .nav-icon-stack.n2{width:24px;flex-basis:24px}',
'body.nav.desktop-workspace #nav-panel .nav-row .nav-icon-stack.n3,body.nav.desktop-workspace .dk-act-row.side .nav-icon-stack.n3{width:29px;flex-basis:29px}',
'body.nav.desktop-workspace #nav-panel .nav-row .nav-icon-stack.n2 .nav-icon-tile.t1,body.nav.desktop-workspace .dk-act-row.side .nav-icon-stack.n2 .nav-icon-tile.t1{left:6.5px}',
'body.nav.desktop-workspace #nav-panel .nav-row .nav-icon-stack.n3 .nav-icon-tile.t1,body.nav.desktop-workspace .dk-act-row.side .nav-icon-stack.n3 .nav-icon-tile.t1{left:7px}',
'body.nav.desktop-workspace #nav-panel .nav-row .nav-icon-stack.n3 .nav-icon-tile.t2,body.nav.desktop-workspace .dk-act-row.side .nav-icon-stack.n3 .nav-icon-tile.t2{left:12px}',
'.tab-cap .nav-icon-stack.n2{width:28px;flex-basis:28px}.tab-cap .nav-icon-stack.n3{width:35px;flex-basis:35px}',
'.tab-cap .nav-icon-stack.n2 .nav-icon-tile.t1{left:7px}.tab-cap .nav-icon-stack.n3 .nav-icon-tile.t1{left:7.5px}.tab-cap .nav-icon-stack.n3 .nav-icon-tile.t2{left:13.5px}'
].join('\n');
function css(){if(document.getElementById('lk-css'))return;var s=document.createElement('style');s.id='lk-css';s.textContent=LOOK_CSS+'\n'+bounceKeyframes();document.head.appendChild(s);}

// The attention bounce: TabPill springs the icon 3.5 pt up (stiffness 380, damping 14), and
// 0.16 s later back down (340, 18). SwiftUI's interpolating springs add up, keeping the first
// one's motion: it overshoots to about 4.5 pt and dips below its rest once.
function springStep(k,c){var w=Math.sqrt(k),z=c/(2*w),wd=w*Math.sqrt(1-z*z);return function(t){return t<=0?0:1-Math.exp(-z*w*t)*(Math.cos(wd*t)+z*w/wd*Math.sin(wd*t));};}
var BOUNCE_UP=springStep(380,14),BOUNCE_DOWN=springStep(340,18),BOUNCE_S=0.8;
function bounceAt(t){return t<0.16?-3.5*BOUNCE_UP(t):3.5*(BOUNCE_DOWN(t-0.16)-BOUNCE_UP(t));}
function bounceKeyframes(){
  var n=Math.round(BOUNCE_S*60),out=[];
  for(var i=0;i<=n;i++){var t=i/n*BOUNCE_S;out.push((100*i/n).toFixed(2)+'%{transform:translateY('+(i===n?0:bounceAt(t)).toFixed(3)+'px)}');}
  return '@keyframes dk-bounce{'+out.join('')+'}\n.nav-icon-stack.dk-bounce{animation:dk-bounce '+BOUNCE_S+'s linear}';
}

function desktop(){return P.isDesktopDocked&&P.isDesktopDocked();}
function relRect(r){return {left:r.left,top:r.top,width:r.width,height:r.height};}
// `node` absolutely placed in `parent` over `rect` (viewport coordinates).
function placeAt(node,parent,rect){
  node.classList.add('lk-ghost');node.style.transform='';parent.appendChild(node);
  var o=node.offsetParent||parent,b=o.getBoundingClientRect();
  node.style.left=(rect.left-b.left-o.clientLeft+o.scrollLeft)+'px';node.style.top=(rect.top-b.top-o.clientTop+o.scrollTop)+'px';
  node.style.width=rect.width+'px';node.style.height=rect.height+'px';
  return node;
}
function fadeOut(node,curve){
  var a=P.playAnimation(node,P.springFrames(curve,function(p){return {opacity:Math.max(0,1-p)};}),curve.duration);
  var done=function(){if(node.parentNode)node.parentNode.removeChild(node);};
  if(a)a.finished.then(done,done);else done();
}

// ── Tabs added, closed and moved (`.animation(layoutAnimation, value: tab ids)`) ──
// Each row and header slides from where it was drawn; a new one fades in where it lands; a gone
// one fades where it was. In the strip the tabs' widths follow the count, so widths move too.
var lastMode=null;
function rows(){
  var out=[],strip=document.querySelector('#nav-tabs .tab-strip'),panel=document.getElementById('nav-panel');
  if(strip&&strip.getClientRects().length)Array.prototype.forEach.call(strip.querySelectorAll('.tab-cap[data-tab]'),function(n){out.push({key:'s'+n.getAttribute('data-tab'),node:n,strip:true});});
  if(panel)Array.prototype.forEach.call(panel.querySelectorAll('.nav-item[data-tab],.nav-session-group[data-session]>.nav-head,.dk-act-row'),function(n){
    var key=n.classList.contains('nav-head')?'h'+n.parentNode.getAttribute('data-session'):n.getAttribute('data-tab')?'t'+n.getAttribute('data-tab'):null;
    if(key)out.push({key:key,node:n});
  });
  return out;
}
function measure(){
  var m={};rows().forEach(function(r){var b=r.node.getBoundingClientRect();if(b.width>0||b.height>0)m[r.key]={rect:relRect(b),node:r.node,strip:!!r.strip,parent:r.node.parentNode};});
  return m;
}
function slide(before,curve){
  var now=rows(),seen={},stripShift=0;
  now.forEach(function(r){
    seen[r.key]=1;
    var old=before[r.key],to=r.node.getBoundingClientRect();
    if(r.node===(old&&old.node)||!(to.width>0||to.height>0))return;
    if(r.strip){
      // Layout puts this tab after the earlier tabs' animated widths: translate the rest of the way.
      var w0=old?old.rect.width:to.width,dx=(old?old.rect.left:to.left)-(to.left+stripShift);
      stripShift+=w0-to.width;
      if(!old){P.playAnimation(r.node,P.springFrames(curve,function(p){return {opacity:p,transform:'translateX('+(dx*(1-p)).toFixed(2)+'px)'};}),curve.duration);return;}
      if(Math.abs(dx)<0.5&&Math.abs(w0-to.width)<0.5)return;
      P.playAnimation(r.node,P.springFrames(curve,function(p){return {transform:'translateX('+(dx*(1-p)).toFixed(2)+'px)',width:(w0+(to.width-w0)*p).toFixed(2)+'px'};}),curve.duration);
      return;
    }
    if(!old){P.playAnimation(r.node,P.springFrames(curve,function(p){return {opacity:p};}),curve.duration);return;}
    var x=old.rect.left-to.left,y=old.rect.top-to.top;
    if(Math.abs(x)<0.5&&Math.abs(y)<0.5)return;
    P.playAnimation(r.node,P.springFrames(curve,function(p){var q=1-p;return {transform:'translate('+(x*q).toFixed(2)+'px,'+(y*q).toFixed(2)+'px)'};}),curve.duration);
  });
  // Rows gone: their last picture fades where it was (a tab closed, a session folded away).
  Object.keys(before).forEach(function(k){
    var old=before[k];if(seen[k]||old.node.isConnected)return;
    var host=old.strip?document.querySelector('#nav-tabs .tab-strip'):document.getElementById('nav-panel');
    if(!host)return;
    fadeOut(placeAt(old.node,host,old.rect),curve);
  });
}

// ── Show Activity (⌘.) with a sidebar: `listSwap` and `activityGlide` ──
// The list on screen fades out over 0.1 s and the other fades in from 0.13 s over 0.14 s (ease
// out); the selected row glides to its place in the other list over 0.25 s, between one and two
// lines tall.
var EASE_OUT='cubic-bezier(0,0,.58,1)',GLIDE='cubic-bezier(.25,.46,.45,.94)';
function selectedRow(panel){return panel.querySelector('.dk-act-row.side.sel')||(panel.querySelector('.nav-item>.nav-row.current')||{}).parentNode||null;}
function swap(before){
  var panel=document.getElementById('nav-panel');if(!panel||!before)return;
  // Drawn again? (A hidden panel is not.)
  var gone=before.nodes.filter(function(n){return n.parentNode!==panel;});if(!gone.length)return;
  var parent=panel.parentNode,r=before.rect,layer=document.createElement('div');layer.className='lk-swap';
  gone.forEach(function(n){layer.appendChild(n);});
  placeAt(layer,parent,r);layer.classList.remove('lk-ghost');layer.scrollTop=before.scroll;
  var inner=document.createElement('div');inner.style.cssText='position:relative;top:'+(-before.scroll)+'px';
  while(layer.firstChild)inner.appendChild(layer.firstChild);layer.appendChild(inner);
  var out=layer.animate([{opacity:1},{opacity:0}],{duration:100,easing:EASE_OUT,fill:'forwards'});
  out.finished.then(function(){layer.remove();},function(){layer.remove();});
  panel.animate([{opacity:0},{opacity:1}],{duration:140,delay:130,easing:EASE_OUT,fill:'backwards'});
  var to=selectedRow(panel),from=before.sel;
  if(!to||!from)return;
  var a=to.getBoundingClientRect();if(!(a.height>0))return;
  if(before.selNode)before.selNode.style.visibility='hidden';
  var g=to.cloneNode(true);g.style.overflow='hidden';placeAt(g,parent,from);g.style.zIndex=5;
  to.style.visibility='hidden';
  var o=g.offsetParent||parent,b=o.getBoundingClientRect(),ox=b.left+o.clientLeft-o.scrollLeft,oy=b.top+o.clientTop-o.scrollTop;
  var glide=g.animate([{left:(from.left-ox)+'px',top:(from.top-oy)+'px',width:from.width+'px',height:from.height+'px'},
    {left:(a.left-ox)+'px',top:(a.top-oy)+'px',width:a.width+'px',height:a.height+'px'}],{duration:250,easing:GLIDE,fill:'forwards'});
  var done=function(){g.remove();to.style.visibility='';};
  glide.finished.then(done,done);
}

// The page calls this as render() starts: what is drawn now, to move from once the new rows are.
G._wbFlip=function(){
  if(!desktop())return;
  var curve=P.springCurve&&P.springCurve(),mode=!!(P.activityShown()&&P.isSideStyle());
  var changed=lastMode!==null&&mode!==lastMode;lastMode=mode;
  if(!curve)return;
  var panel=document.getElementById('nav-panel');
  var pr=panel&&panel.getBoundingClientRect();
  if(changed&&pr&&pr.width>0&&P.sidebarOpen()){
    var sel=selectedRow(panel);
    var before={rect:relRect(pr),scroll:panel.scrollTop,nodes:Array.prototype.slice.call(panel.childNodes),sel:sel&&relRect(sel.getBoundingClientRect()),selNode:sel};
    queueMicrotask(function(){swap(before);});
    return;
  }
  // Most renders (activity, titles, a tab switch) move no row: measure only when the rows change.
  var key=rowsKey();if(key===lastRows)return;lastRows=key;
  var m=measure();
  queueMicrotask(function(){try{slide(m,curve);}catch(e){P.log('look:slide',e);}});
};
var lastRows='';
function rowsKey(){
  var t=P.tree(),f=document.getElementById('nav-filter-input');
  return JSON.stringify([t&&t.sessions.map(function(s){return [s.id,s.tabs.map(function(x){return x.id;})];}),P.tabStyle(),P.sidebarOpen(),f&&f.value,P.collapsed(),
    document.querySelector('#nav-tabs')&&document.querySelector('#nav-tabs').clientWidth]);
}

// ── Fugue Server lost (presentServerUnavailable) ──
// The app's alert when its server stops or cannot be reached: "Fugue Server is not running",
// Try Again (connect now), Cancel. The page's server is the same fugue-server: once no terminal on
// screen keeps a connection (it stopped), or an idle link stops answering pings (it stalled), the
// page shows the alert; it goes when a connection opens again. A page cannot open the server's
// log, so Show Server Log is left out. The phone keeps its banner.
var lost=null,lostSince=0,PING_IDLE=10000,PING_WAIT=5000;
function sessions(){return (P.shownIds()||[]).map(function(id){var e=P.entry(id);return e&&e.session;}).filter(Boolean);}
function linkUp(){return sessions().some(function(s){return s.ws&&s.ws.readyState===1&&!s._lkStalled;});}
function everConnected(){return sessions().some(function(s){return s.hasConnected;});}
function appIcon(){
  return '<svg viewBox="0 0 64 64" aria-hidden="true"><rect x="3" y="3" width="58" height="58" rx="13.5" fill="#1a1b26"/><rect x="4" y="4" width="56" height="56" rx="12.5" fill="none" stroke="#3b4261" stroke-width="1.6"/><path d="M19 23l13 9-13 9" fill="none" stroke="#7aa2f7" stroke-width="5" stroke-linecap="round" stroke-linejoin="round"/><path d="M35 41h12" stroke="#c0caf5" stroke-width="5" stroke-linecap="round"/></svg>'+
    '<svg class="lk-badge" viewBox="0 0 28 26" aria-hidden="true"><path d="M14 1.5L27 24.5H1z" fill="#ffcc00" stroke="#b38f00" stroke-width="1" stroke-linejoin="round"/><path d="M14 9v8" stroke="#1a1a1a" stroke-width="2.6" stroke-linecap="round"/><circle cx="14" cy="20.6" r="1.5" fill="#1a1a1a"/></svg>';
}
function showLost(){
  if(lost||!desktop())return;
  css();
  var wrap=document.createElement('div');wrap.id='lk-lost';wrap.setAttribute('role','alertdialog');wrap.setAttribute('aria-modal','true');
  var box=document.createElement('div');box.className='lk-alert';
  var icon=document.createElement('div');icon.className='lk-icon';icon.innerHTML=appIcon();box.appendChild(icon);
  var h=document.createElement('h2');h.textContent=T('Fugue Server is not running');box.appendChild(h);
  var p=document.createElement('p');p.textContent=T('Fugue runs every terminal in Fugue Server, and it could not be started or reached.');box.appendChild(p);
  var btns=document.createElement('div');btns.className='lk-btns';
  var cancel=document.createElement('button');cancel.type='button';cancel.textContent=T('Cancel');
  var retry=document.createElement('button');retry.type='button';retry.className='lk-default';retry.textContent=T('Try Again');
  btns.appendChild(cancel);btns.appendChild(retry);box.appendChild(btns);wrap.appendChild(box);
  wrap.setAttribute('aria-labelledby','lk-lost-title');h.id='lk-lost-title';
  cancel.onclick=function(){hideLost(true);};
  retry.onclick=function(){sessions().forEach(function(s){s._lkStalled=false;if(s.ws&&s.ws.readyState===1)return;if(s.resumeReconnect)s.resumeReconnect(0);});};
  wrap.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Escape'){e.preventDefault();hideLost(true);}else if(e.key==='Enter'){e.preventDefault();retry.click();}});
  document.body.appendChild(wrap);lost={node:wrap,dismissed:false};
  setTimeout(function(){try{retry.focus({preventScroll:true});}catch(_e){retry.focus();}},0);
}
function hideLost(dismissed){
  if(!lost)return;if(lost.node.parentNode)lost.node.parentNode.removeChild(lost.node);
  lost=dismissed?{dismissed:true}:null;
  if(!dismissed&&P.focusActivePaneTerm)P.focusActivePaneTerm();
}
function lostTick(){
  if(!desktop()||document.hidden){lostSince=0;return;}
  var now=Date.now();
  // A stalled link: pinged after 10 s of silence, no answer in 5 s.
  sessions().forEach(function(s){
    var ws=s.ws;if(!ws||ws.readyState!==1){s._lkPing=0;return;}
    var rx=s._lkRx||now;if(!s._lkRx)s._lkRx=now;
    if(s._lkPing){if(now-s._lkPing>PING_WAIT){s._lkPing=0;s._lkStalled=true;}return;}
    if(now-rx>=PING_IDLE){s._lkPing=now;try{ws.send('{"type":"ping"}');}catch(_e){P.log('look:ping',_e);}}
  });
  if(linkUp()){lostSince=0;if(lost)hideLost(false);return;}
  if(!everConnected())return;
  if(!lostSince)lostSince=now;
  // The app shows its alert when a terminal fails to open; the page waits out a short blip.
  if(now-lostSince>=1500&&!lost)showLost();
}
if(typeof FugueTerminalSession==='function'&&!document.body.classList.contains('touch')){
  var handle=FugueTerminalSession.prototype.handleMessage;
  FugueTerminalSession.prototype.handleMessage=function(d){this._lkRx=Date.now();this._lkPing=0;if(this._lkStalled){this._lkStalled=false;}return handle.apply(this,arguments);};
  setInterval(lostTick,1000);
}
// Shares window._wbLook with the look settings above (the harness reads both).
var LK=G._wbLook||(G._wbLook={});LK.bounceAt=bounceAt;LK.bounceSeconds=BOUNCE_S;LK.lostShown=function(){return !!(lost&&lost.node);};LK.showLost=showLost;LK.tick=lostTick;
if(desktop()){css();lastMode=!!(P.activityShown()&&P.isSideStyle());}
})();

// ── Look and behaviour (phase 7), the desktop layout: Interface Style and Tint, the tab icons'
// count and colour, the sidebar's text size, Customize View's buttons, the pane fades (Inactive
// Pane Fade; Fade Panes for Inactive Windows, where the page losing focus is the app's window
// losing key), Border on Active Pane, Focus Follows Mouse, and Customize View's check marks. ──
var LOOK_CSS=[
// Inactive Pane Fade: the unfocused panes' overlay (index.html draws the app's default until this
// file sets the colour and amount for the chosen fade and pane style).
'body.nav.desktop-workspace #pane-stage.has-splits .pane-card:not(.focused)::after{background:var(--wb-dim,var(--wt-dim));opacity:var(--wb-dim-a,var(--wt-dim-a))}',
'body.nav.desktop-workspace.wb-nodim #pane-stage.has-splits .pane-card:not(.focused)::after{display:none}',
// The page without focus (Fade Panes for Inactive Windows): every pane, focused or not, at once.
'body.nav.desktop-workspace.wb-blurred .pane-card::after{content:"";position:absolute;inset:0;z-index:3;pointer-events:none;border-radius:9px;display:block!important;background:var(--wb-bdim)!important;opacity:var(--wb-bdim-a)!important}',
'body.nav.desktop-workspace.wb-blurred .pane-card.focused::after{background:var(--wb-fdim)!important;opacity:var(--wb-fdim-a)!important}',
'body.nav.desktop-workspace.wb-blurred.dk-compact .pane-card::after{border-radius:0}',
// Border on Active Pane: 2 pt inside the pane's frame (its own 1 pt border in the colour, and 1 pt
// more inside it, above the terminal); Fade is 0.16 s ease-in-out between panes.
'body.nav.desktop-workspace.wb-border .pane-card{transition:border-color .16s ease-in-out}',
'body.nav.desktop-workspace.wb-border .pane-card::before{content:"";position:absolute;inset:0;border:1px solid transparent;border-radius:9px;pointer-events:none;z-index:8;transition:border-color .16s ease-in-out}',
'body.nav.desktop-workspace.wb-border .pane-card.focused{border-color:var(--wb-border-c)}',
'body.nav.desktop-workspace.wb-border .pane-card.focused::before{border-color:var(--wb-border-c)}',
'body.nav.desktop-workspace.dk-compact.wb-border .pane-card::before{border-radius:0}',
'body.nav.desktop-workspace.wb-border.wb-border-move .pane-card,body.nav.desktop-workspace.wb-border.wb-border-off .pane-card,body.dk-still.wb-border .pane-card,',
'body.nav.desktop-workspace.wb-border.wb-border-move .pane-card::before,body.nav.desktop-workspace.wb-border.wb-border-off .pane-card::before,body.dk-still.wb-border .pane-card::before{transition:none}',
'body.nav.desktop-workspace.wb-border.wb-border-move .pane-card.focused{border-color:var(--wt-border-solid)}',
'body.nav.desktop-workspace.wb-border.wb-border-move .pane-card.focused::before{border-color:transparent}',
'#wb-border{position:fixed;z-index:70;pointer-events:none;border:2px solid var(--wb-border-c);border-radius:10px;box-sizing:border-box;display:none;',
'  transition:left .3s cubic-bezier(.25,.9,.3,1),top .3s cubic-bezier(.25,.9,.3,1),width .3s cubic-bezier(.25,.9,.3,1),height .3s cubic-bezier(.25,.9,.3,1)}',
'body.wb-border.wb-border-move #wb-border{display:block}body.dk-compact #wb-border{border-radius:0}body.dk-still #wb-border{transition:none}',
// Tab icons: how many of a tab's program icons show, and which keep their colour.
'body.nav.desktop-workspace.wb-tic-0 :is(.tab-cap,#nav-panel .nav-row) .nav-icon-stack{display:none}',
'body.nav.desktop-workspace.wb-tic-1 :is(.tab-cap,#nav-panel .nav-row) .nav-icon-tile:not(.t0),body.nav.desktop-workspace.wb-tic-2 :is(.tab-cap,#nav-panel .nav-row) .nav-icon-tile.t2{display:none}',
'body.nav.desktop-workspace.wb-tcol-never :is(.tab-cap,#nav-panel .nav-row) .nav-icon-tile,',
'body.nav.desktop-workspace.wb-tcol-activeTabs :is(.tab-cap:not(.sel),#nav-panel .nav-row:not(.current)) .nav-icon-tile,',
'body.nav.desktop-workspace.wb-tcol-activePanes :is(.tab-cap:not(.sel),#nav-panel .nav-row:not(.current)) .nav-icon-tile,',
'body.nav.desktop-workspace.wb-tcol-activePanes :is(.tab-cap.sel,#nav-panel .nav-row.current) .nav-icon-tile:not(.t0){filter:grayscale(1)}',
// Sidebar text size (System, 13–15 pt): the rows' captions.
'body.nav.desktop-workspace #nav-panel .nav-item>.nav-row{font-size:var(--wb-side-text,13px)}',
// Customize View › Tab Buttons and Pane Buttons.
'body.nav.desktop-workspace.wb-hide-tb-activity [data-act="activity"],body.nav.desktop-workspace.wb-hide-tb-commandPalette [data-act="palette"],',
'body.nav.desktop-workspace.wb-hide-tb-newTab #nav-quick-add,body.nav.desktop-workspace.wb-hide-tb-newTab [data-act="newTab"]{display:none!important}',
'body.wb-hide-pb-splitRight .pane-act.p0,body.wb-hide-pb-splitDown .pane-act.p1,body.wb-hide-pb-floatPane .pane-act.p2,body.wb-hide-pb-zoomPane .pane-act.p3,body.wb-hide-pb-minimizeFloating .pane-act.p4,body.wb-hide-pb-closePane .pane-act.p5{display:none!important}',
// The phone (its settings panel sets these too): the tabs sheet is its sidebar, the title bar's
// chip its selected tab, and the pane on screen its active pane.
'body.nav:not(.desktop-workspace).wb-tic-0 :is(#nav-panel .dp-av,#nav-icon .nav-icon-stack){display:none}',
'body.nav:not(.desktop-workspace).wb-tcol-never :is(#nav-panel .dp-av img,#nav-icon .nav-icon-tile),',
'body.nav:not(.desktop-workspace):is(.wb-tcol-activeTabs,.wb-tcol-activePanes) #nav-panel .dw-row:not([aria-current]) .dp-av img{filter:grayscale(1)}',
'body.nav:not(.desktop-workspace).wb-side-set #nav-panel .dp-l1 b{font-size:var(--wb-side-text)}',
'body.nav:not(.desktop-workspace).wb-border #primary-pane-card::before{content:"";position:absolute;inset:0;border:2px solid var(--wb-border-c);pointer-events:none;z-index:8}',
'body.nav:not(.desktop-workspace).wb-border.wb-border-in #primary-pane-card::before{animation:wb-border-in .16s ease-in-out}',
'@keyframes wb-border-in{from{opacity:0}}body.nav:not(.desktop-workspace) #wb-border{display:none!important}',
// The phone's Text sheet, where a long press selects the terminal's text (and Find selects its
// matches), in the terminal's selection colours.
'#ts-text::selection{background:var(--wb-sel-bg,Highlight);color:var(--wb-sel-fg,currentColor)}'
].join('\n');
var TAB_BUTTON_IDS=['activity','commandPalette','newTab'],PANE_BUTTON_IDS=['splitRight','splitDown','floatPane','zoomPane','minimizeFloating','closePane'];
var lookStyle=null,chromeSaved=null,pageBlurred=typeof document.hasFocus==='function'?!document.hasFocus():false;
function rgbOf(hex){var m=/^#?([0-9a-f]{6})$/i.exec(String(hex||'').trim());if(!m)return null;var n=parseInt(m[1],16);return [n>>16,n>>8&255,n&255];}
function hexOf(c){return '#'+c.map(function(v){var h=Math.max(0,Math.min(255,Math.round(v))).toString(16);return h.length<2?'0'+h:h;}).join('');}
function cssVar(name){return getComputedStyle(document.documentElement).getPropertyValue(name).trim();}
// Interface Style and Tint (TerminalTheme's init): untinted or Glass chrome takes the app's neutral
// surfaces; untinted text its neutral inks; Glass also a neutral pane and border. Glass's material
// lets the desktop behind the window show through in the app: a browser cannot show what is
// behind its window, so the page's Glass is these colours, solid.
var CHROME_VARS=['--wt-win','--wt-chrome','--wt-sel-tab','--wt-tab-track','--wt-tab-divider','--wt-tab-stroke-outer','--wt-tab-stroke-inner',
  '--wt-bg','--wt-inact','--wt-border-solid','--wt-border','--wt-fg','--wt-fg-rgb','--wt-sec','--wt-ter'];
function applyChrome(){
  var root=document.documentElement.style,glass=look('interfaceStyle')==='glass',tint=look('tint')!==false,dark=PR.isDark();
  if(chromeSaved){Object.keys(chromeSaved).forEach(function(k){if(chromeSaved[k])root.setProperty(k,chromeSaved[k]);else root.removeProperty(k);});chromeSaved=null;}
  document.body.classList.toggle('wb-glass',glass);
  if(!glass&&tint)return;
  chromeSaved={};CHROME_VARS.forEach(function(k){chromeSaved[k]=root.getPropertyValue(k);});
  var v={'--wt-win':dark?'#242426':'#ececee','--wt-sel-tab':dark?'#3a3a3c':'#fafafa','--wt-tab-track':dark?'#303032':'#e5e5e7','--wt-tab-divider':dark?'#48484a':'#d4d4d6'};
  v['--wt-chrome']=v['--wt-win'];v['--wt-tab-stroke-outer']=v['--wt-tab-stroke-inner']=v['--wt-tab-divider'];
  if(glass){var n=neutralPane(dark);v['--wt-bg']=n;v['--wt-inact']=n;v['--wt-border-solid']=dark?'#424244':'#dedee1';v['--wt-border']=v['--wt-border-solid'];}
  if(!tint){v['--wt-fg']=dark?'#f2f2f2':'#282828';v['--wt-fg-rgb']=rgbOf(v['--wt-fg']).join(',');v['--wt-sec']=dark?'#a3a3a5':'#777779';v['--wt-ter']=dark?'#777779':'#969698';}
  Object.keys(v).forEach(function(k){root.setProperty(k,v[k]);});
}
// The pane fades (PanePresentation, WorkspaceMaterialRecipes.classicThemedContentOpacity): an
// inactive pane is unfocused, or any pane while the page is unfocused and that fade is on. Its
// surface turns the inactive surface, its content is tinted to the given opacity. The page draws
// both with one overlay of colour O at alpha a: the background lands exactly on the app's, text
// within a few percent. Surface alone uses the least alpha that reaches the inactive surface.
function contentOpacity(dark,compact,active,focused){
  if(active)return focused?1:(dark||compact?.7:.6);
  if(focused)return dark?.8:(compact?.6:.85);
  return !dark&&compact?.6:.5;
}
function fadeOverlay(focused,blurred){
  var mode=look('inactiveFade'),fadeWin=look('fadeInactiveWindows')!==false,dark=PR.isDark(),compact=PR.get('paneStyle')==='compact';
  var windowOff=blurred&&fadeWin,inactive=!focused||windowOff;
  if(!inactive||mode==='none')return null;
  var surface=mode==='surface'||mode==='surfaceAndContent',content=mode==='content'||mode==='surfaceAndContent';
  var glassOrOff=look('interfaceStyle')==='glass'||windowOff;
  var op=content?(glassOrOff?contentOpacity(dark,compact,!windowOff,focused):(dark||compact?.7:.6)):1;
  var bg=rgbOf(cssVar('--wt-bg'))||[0,0,0],inact=rgbOf(cssVar('--wt-inact'))||bg,win=rgbOf(cssVar('--wt-win'))||inact;
  var tintC=compact?win:inact;
  if(!surface){return op<1?{c:hexOf(tintC),a:1-op}:null;}
  if(op<1){
    var a=1-op,target=[0,1,2].map(function(i){return a*tintC[i]+(1-a)*inact[i];});
    return {c:hexOf([0,1,2].map(function(i){return (target[i]-(1-a)*bg[i])/a;})),a:a};
  }
  var need=0;
  [0,1,2].forEach(function(i){var s=inact[i],b=bg[i];if(s<b)need=Math.max(need,1-s/b);else if(s>b)need=Math.max(need,(s-b)/(255-b));});
  if(need<=0)return null;
  return {c:hexOf([0,1,2].map(function(i){return (inact[i]-(1-need)*bg[i])/need;})),a:need};
}
function setOverlayVars(prefix,o){var root=document.documentElement.style;root.setProperty(prefix,o?o.c:'transparent');root.setProperty(prefix+'-a',o?String(Math.round(o.a*1000)/1000):'0');}
function applyFades(){
  var dim=fadeOverlay(false,false);
  document.body.classList.toggle('wb-nodim',!dim);
  setOverlayVars('--wb-dim',dim);
  var blurred=pageBlurred&&look('fadeInactiveWindows')!==false&&look('inactiveFade')!=='none';
  document.body.classList.toggle('wb-blurred',blurred);
  if(blurred){setOverlayVars('--wb-bdim',fadeOverlay(false,true));setOverlayVars('--wb-fdim',fadeOverlay(true,true));}
  applyBorder();
}
window.addEventListener('blur',function(){pageBlurred=true;applyFades();});
window.addEventListener('focus',function(){pageBlurred=false;applyFades();});
// Border on Active Pane (PaneBehaviorPreferences): the accent (the Mac's, which the app sends),
// the theme's cursor or foreground, or a custom colour, at its opacity, 45 % of it while the page
// is unfocused. Move glides one border between panes (spring 0.22 s, damping 0.86).
var borderEl=null,borderObs=null,borderRaf=0;
function borderColour(){
  var mode=look('activeBorderColor'),hex=mode==='cursor'?cssVar('--wt-cursor'):mode==='foreground'?cssVar('--wt-fg'):(PR.get('activeBorderHex')||(mode==='accent'?'#007AFF':LOOK_DEFAULTS.activeBorderHex));
  var c=rgbOf(hex)||[0,122,255],a=Math.max(.15,Math.min(1,+look('activeBorderOpacity')||.85))*(pageBlurred?.45:1);
  return 'rgba('+c.join(',')+','+(Math.round(a*1000)/1000)+')';
}
function placeBorder(){
  borderRaf=0;if(!borderEl)return;
  var card=document.querySelector('#pane-stage .pane-card.focused');
  if(!card){borderEl.style.visibility='hidden';return;}
  if(!borderEl.parentNode)document.body.appendChild(borderEl);
  var r=card.getBoundingClientRect();
  borderEl.style.visibility='';
  borderEl.style.left=r.left+'px';borderEl.style.top=r.top+'px';borderEl.style.width=r.width+'px';borderEl.style.height=r.height+'px';
}
function scheduleBorder(){if(!borderRaf)borderRaf=requestAnimationFrame(placeBorder);}
function applyBorder(){
  var on=look('activeBorder')===true,anim=look('activeBorderAnimation'),b=document.body;
  b.classList.toggle('wb-border',on);b.classList.toggle('wb-border-move',on&&anim==='move');b.classList.toggle('wb-border-off',on&&anim==='off');
  document.documentElement.style.setProperty('--wb-border-c',borderColour());
  var move=on&&anim==='move';
  if(move&&!borderEl){
    borderEl=el('div');borderEl.id='wb-border';
    var host=document.getElementById('pane-stage');
    if(host&&typeof MutationObserver!=='undefined'){borderObs=new MutationObserver(scheduleBorder);borderObs.observe(host,{subtree:true,attributes:true,attributeFilter:['class','style'],childList:true});}
    window.addEventListener('resize',scheduleBorder);
  }else if(!move&&borderEl){if(borderObs)borderObs.disconnect();borderObs=null;window.removeEventListener('resize',scheduleBorder);if(borderEl.parentNode)borderEl.parentNode.removeChild(borderEl);borderEl=null;}
  if(borderEl)scheduleBorder();
}
// Tab icons, sidebar text size, Customize View's buttons.
function applyChromeClasses(){
  var b=document.body,n=Math.min(+look('tabIconCount'),P.isSideStyle()?3:5),col=look('tabIconColor'),side=+look('sidebarTextSize')||0;
  [0,1,2].forEach(function(k){b.classList.toggle('wb-tic-'+k,n===k);});
  ['never','activeTabs','activePanes'].forEach(function(k){b.classList.toggle('wb-tcol-'+k,col===k);});
  // System: 13 pt (the app's 15 pt for large sidebar icons is a macOS setting the page cannot read).
  document.documentElement.style.setProperty('--wb-side-text',(side?Math.max(13,Math.min(15,side)):13)+'px');
  b.classList.toggle('wb-side-set',side>0);
  TAB_BUTTON_IDS.forEach(function(k){b.classList.toggle('wb-hide-tb-'+k,look('tabButton.'+k)===false);});
  PANE_BUTTON_IDS.forEach(function(k){b.classList.toggle('wb-hide-pb-'+k,look('paneButton.'+k)===false);});
}
// Focus Follows Mouse (Workspace.canAcceptFocusFollowsMouse): the pointer moving over another
// pane's terminal, with no button down, focuses it, unless the palette, a menu, the Activity
// popover, a drag or a text field has the page's attention.
function onHoverFocus(e){
  if(look('focusFollowsMouse')!==true||e.buttons||!P.isDesktopDocked())return;
  var t=e.target,host=t&&t.closest&&t.closest('.pane-term-host,#terminal');if(!host)return;
  var card=host.closest('.pane-card'),id=card&&card.getAttribute('data-pane');if(!id||id===P.focusedPaneId())return;
  if(st.open||document.querySelector('.mk-menu,.dk-act-pop')||document.body.classList.contains('dk-dragging'))return;
  var a=document.activeElement;if(a&&/^(INPUT|TEXTAREA)$/.test(a.tagName)&&!a.classList.contains('xterm-helper-textarea'))return;
  P.focusPane(id);
}
document.addEventListener('mousemove',onHoverFocus,{passive:true});
// The Text sheet's selection: the terminal theme's selection colours, or its text and background
// for Cell Foreground / Cell Background (the sheet's text is one colour on one background).
function applySelectionVars(){
  var root=document.documentElement.style,base=(G._wbGetXtermTheme&&G._wbGetXtermTheme())||{};
  function pick(src,theme){return src==='cellForeground'?cssVar('--wt-fg'):src==='cellBackground'?cssVar('--wt-win'):theme;}
  var bg=pick(look('selectionBg'),base.selectionBackground),fg=pick(look('selectionFg'),base.selectionForeground);
  if(bg)root.setProperty('--wb-sel-bg',bg);else root.removeProperty('--wb-sel-bg');
  if(fg)root.setProperty('--wb-sel-fg',fg);else root.removeProperty('--wb-sel-fg');
}
function applyLook(){applyChrome();applyFades();applyChromeClasses();applySelectionVars();}
// The phone shows another pane: the border fades in on it (Fade; Move and Off have no pane to
// move from on a phone's one-pane screen).
(function(){
  var prev=G._wbMobileRetarget;if(typeof prev!=='function')return;
  G._wbMobileRetarget=function(){
    var r=prev.apply(this,arguments),b=document.body;
    if(look('activeBorder')===true&&look('activeBorderAnimation')==='fade'&&!P.isDesktopDocked()){b.classList.remove('wb-border-in');void b.offsetWidth;b.classList.add('wb-border-in');}
    return r;
  };
})();
// Copy on selection in the phone's Text sheet: what a finger selects there (not Find's matches)
// goes to the clipboard once the selection settles, or at once when the finger lifts.
(function(){
  var touched=0,last='',timer=0;
  function selected(){
    var s=window.getSelection&&window.getSelection(),pre=document.getElementById('ts-text');
    if(!s||!pre||!s.rangeCount||s.isCollapsed||!pre.contains(s.anchorNode))return '';
    var a=document.activeElement;if(a&&a.id==='ts-find')return '';
    return String(s);
  }
  function copyNow(){if(look('copyOnSelect')!==true||Date.now()-touched>30000)return;var t=selected();if(t&&t!==last){last=t;copyToClipboard(t);}}
  function inPre(e){return e.target&&e.target.closest&&e.target.closest('#ts-text');}
  document.addEventListener('touchstart',function(e){if(inPre(e)){touched=Date.now();last='';}},{passive:true,capture:true});
  document.addEventListener('touchend',function(e){if(inPre(e)){touched=Date.now();setTimeout(copyNow,0);}},{passive:true,capture:true});
  document.addEventListener('selectionchange',function(){if(look('copyOnSelect')!==true||!touched)return;clearTimeout(timer);timer=setTimeout(copyNow,350);});
})();
function ensureLook(){if(lookStyle)return;lookStyle=el('style');lookStyle.id='wb-look-style';lookStyle.textContent=LOOK_CSS;document.head.appendChild(lookStyle);}
ensureLook();applyLook();
PR.onChange(function(_p,keys){
  if(keys.some(function(k){return k in LOOK_DEFAULTS||/^(colorScheme|lightTheme|darkTheme|paneStyle|tabStyle)$/.test(k);}))applyLook();
});
if(G._wbOnThemeApplied)G._wbOnThemeApplied(function(){chromeSaved=null;applyLook();});
if(window.matchMedia){var mq=window.matchMedia('(prefers-color-scheme: dark)');if(mq.addEventListener)mq.addEventListener('change',function(){setTimeout(applyLook,0);});}
// Customize View (the toolbar's and sidebar's menus): Interface Style, Tint with Theme, Tab Buttons
// and Pane Buttons with real check marks. `ask` true: is it checked?
var CUSTOMIZE_IDS={palette:'commandPalette',float:'floatPane',zoom:'zoomPane',minimize:'minimizeFloating',close:'closePane'};
G._wbPalettePages.customize=function(key,value,ask){
  var id=CUSTOMIZE_IDS[value]||value;
  if(key==='interface'){if(ask)return look('interfaceStyle')===value;return PR.set({interfaceStyle:value});}
  if(key==='tint'){if(ask)return look('tint')!==false;return PR.set({tint:look('tint')===false});}
  if(key==='tabButton'||key==='paneButton'){var k=key+'.'+id,on=look(k)!==false;if(ask)return on;var o={};o[k]=!on;return PR.set(o);}
  return ask?false:undefined;
};
P.webShellURL=function(done){
  P.api('POST',{action:'webShellLink'}).then(function(j){
    var dir=location.pathname.replace(/\/+$/,'').replace(/\/[^\/]+$/,'').replace(/\/s$/,'');
    done(location.origin+dir+j.link);
  }).catch(P.fail);
};

// ── Deck mode: conversation. What Fugue Agents draws of an agent's conversation, from the server's
// reading of its log (nav deckTranscript, deck_log.rs): the turns (DeckTimelineTurnRow), the work
// log of an answer (DeckWorkLogView: thoughts, tool rows with their output, diff, to-dos and a
// subagent's steps), Markdown (DeckMarkdownParser, DeckMarkdownView, DeckCodeTokenizer), images a
// prompt carried, "加载更早的记录", the working strip and the goal card (DeckGoalBannerView). Its
// words are Deck's Chinese on a Chinese page, English on an English one (D). The rest of Deck mode (sidebar, header,
// composer, the cards that ask) draws around it and calls in through G._wbDeckConv. ──
(function(){
// Deck mode's words, the chrome's included: on a Chinese page Deck's own Chinese, on an English
// page English (the keys). Where the app's table words a key otherwise than Deck does, Deck's wins.
var DECK_OWN={'Copy':1,'Copied':1,'Failed':1,'Cancelled':1,'Completed':1,'Started':1,'Removed':1,'Added':1,'Details':1,'Decline':1,'OK':1,'Cancel':1,'To-dos':1,'All Done':1,'Read {0}':1,'Write {0}':1};
function D(s){return core.zh?((DECK_OWN[s]&&WEB_ZH[s])||ZH[s]||WEB_ZH[s]||s):s;}
function F(s){var a=arguments;return D(s).replace(/\{(\d)\}/g,function(_m,i){return a[+i+1];});}
var CSS=[
'#deck{--d-dadd:rgba(22,163,74,.09);--d-ddel:rgba(220,38,38,.09);--d-hunk:#1E4ED8;--d-term:#181A20;--d-skw:#912AC7;--d-sty:#0E7490;--d-sst:#16853E;--d-snu:#C25E0A;--d-sco:#828A99}',
'html[data-appearance="dark"] #deck{--d-dadd:rgba(34,197,94,.12);--d-ddel:rgba(239,68,68,.13);--d-hunk:#93C5FD;--d-term:#E5E7EB;--d-skw:#D2A8FE;--d-sty:#7ED3FC;--d-snu:#FDBA74;--d-sst:#86EFAC;--d-sco:#747C8B}',
'#deck .dw-col{gap:20px;padding:18px 26px 23px}',
'#deck .dw-turn{content-visibility:auto;contain-intrinsic-size:auto 160px}#deck .dw-turn.dw-near{content-visibility:visible}',
'#deck .dw-turn.dw-asst{gap:10px}',
// Markdown (DeckMarkdownView): 11 pt between blocks.
'#deck .dw-md{display:flex;flex-direction:column;gap:11px;min-width:0;font-size:13.8px;line-height:1.53;user-select:text;overflow-wrap:anywhere;color:var(--d-fg)}',
'#deck .dw-md p{margin:0;white-space:pre-wrap}',
'#deck .dw-md .h{margin:0;font-weight:600;line-height:1.35;white-space:pre-wrap}#deck .dw-md .h1{font-size:18px;padding-top:4px}#deck .dw-md .h2{font-size:15.5px;padding-top:4px}#deck .dw-md .h3{font-size:14.2px;padding-top:1px}#deck .dw-md .h4{font-size:13.5px;padding-top:1px}',
'#deck .dw-md .ul,#deck .dw-md .ol{display:flex;flex-direction:column;gap:6px}#deck .dw-md .ul{padding-left:4px}#deck .dw-md .ol{padding-left:2px}',
'#deck .dw-md .li{display:flex;align-items:baseline;gap:9px;line-height:1.52}#deck .dw-md .ol .li{gap:8px}',
'#deck .dw-md .li>i{flex:0 0 4.5px;width:4.5px;height:4.5px;border-radius:50%;background:var(--d-fg3);transform:translateY(-2px)}',
'#deck .dw-md .li>b{flex:0 0 auto;min-width:18px;text-align:right;font:500 13px var(--d-mono);color:var(--d-fg3);font-variant-numeric:tabular-nums}',
'#deck .dw-md .li>span{min-width:0;white-space:pre-wrap}',
'#deck .dw-md .bq{position:relative;padding:2px 0 2px 12px;color:var(--d-fg2);font-size:13.5px;line-height:1.52;white-space:pre-wrap}#deck .dw-md .bq::before{content:"";position:absolute;left:0;top:2px;bottom:2px;width:2.5px;border-radius:1.5px;background:var(--d-border2)}',
'#deck .dw-md hr{width:100%;height:1px;margin:4px 0;border:0;background:var(--d-border)}',
'#deck .dw-md code{border-radius:3px;background:var(--d-pill);font-family:var(--d-mono);font-size:max(11.5px,calc(1em - 1.3px));padding:0 1px}',
'#deck .dw-md a{color:var(--d-accent);text-decoration:none;cursor:pointer}#deck .dw-md a:hover{text-decoration:underline}',
'#deck .dw-md del{text-decoration:line-through}',
'#deck .dw-codeblock{border:1px solid var(--d-border);border-radius:10px;overflow:hidden;background:var(--d-code)}',
'#deck .dw-codeblock>div{display:flex;align-items:center;justify-content:space-between;gap:8px;padding:7px 12px;background:var(--d-codeh);border-bottom:1px solid var(--d-border);font:500 11px/1 var(--d-mono);color:var(--d-fg3)}',
'#deck .dw-codeblock>div button{display:inline-flex;align-items:center;gap:4px;padding:3px 7px;border:0;border-radius:5px;background:var(--d-pill);color:var(--d-fg2);font:500 11px/1 var(--d-font)}',
'#deck .dw-codeblock>div button.done{color:var(--d-green)}',
'#deck .dw-codeblock pre{margin:0;padding:12px 14px;overflow-x:auto;font:12.2px/1.48 var(--d-mono);white-space:pre;color:var(--d-fg)}',
'#deck .k{color:var(--d-skw)}#deck .y{color:var(--d-sty)}#deck .s{color:var(--d-sst)}#deck .n{color:var(--d-snu)}#deck .c{color:var(--d-sco)}#deck .a{color:var(--d-green)}#deck .r{color:var(--d-red)}#deck .u{color:var(--d-hunk)}',
'#deck .dw-table{width:fit-content;max-width:100%;overflow-x:auto;border:1px solid var(--d-border);border-radius:9px}',
'#deck .dw-table table{border-collapse:collapse}',
'#deck .dw-table th{padding:7.5px 11px;background:var(--d-codeh);font:600 12px/1.35 var(--d-font);color:var(--d-fg);text-align:left;border-bottom:1px solid var(--d-border2);white-space:pre-wrap}',
'#deck .dw-table td{padding:7px 11px;background:var(--d-code);border-top:1px solid var(--d-border);font-size:12.2px;line-height:1.4;color:var(--d-fg2);vertical-align:top;white-space:pre-wrap}',
'#deck .dw-table tr:nth-child(odd) td{background:color-mix(in srgb,var(--d-card) 45%,var(--d-canvas))}',
'#deck .dw-table th+th,#deck .dw-table td+td{border-left:1px solid var(--d-border)}',
// A prompt (userMessageView).
'#deck .dw-user{display:flex;flex-direction:column;align-items:flex-end;gap:4px;padding-left:72px}',
'#deck .dw-bubble{display:flex;flex-direction:column;gap:8px;max-width:100%;padding:10px 14px;border:1px solid var(--d-border);border-radius:15px;background:var(--d-bubble);font-size:13.8px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-bubble.img{padding:8px}',
'#deck .dw-squote{display:flex;gap:8px;padding:6px 8px;border:1px solid var(--d-border);border-radius:8px;background:var(--d-pill);white-space:normal}#deck .dw-squote>i{flex:0 0 2.5px;border-radius:1px;background:color-mix(in srgb,var(--d-accent) 70%,transparent)}',
'#deck .dw-squote>div{flex:1;min-width:0;display:flex;flex-direction:column;gap:2px}#deck .dw-squote b{font:600 10.5px/1.3 var(--d-font);color:var(--d-fg3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-squote p{margin:0;font-size:11.5px;line-height:1.45;color:var(--d-fg2);white-space:pre-wrap;overflow-wrap:anywhere;display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden}#deck .dw-squote p.open{display:block}',
'#deck .dw-squote button{align-self:flex-start;display:inline-flex;align-items:center;gap:3px;margin-top:2px;padding:0;border:0;background:none;color:var(--d-fg3);font:500 10.5px var(--d-font)}',
'#deck .dw-imgs{display:flex;flex-direction:column;gap:6px}#deck .dw-imgs>div{display:flex;gap:6px}',
'#deck .dw-img{position:relative;display:block;border:1px solid var(--d-border);border-radius:8px;overflow:hidden;background:var(--d-code);cursor:zoom-in}#deck .dw-img img{display:block;width:100%;height:100%;object-fit:cover}',
'#deck .dw-img b{position:absolute;left:5px;top:5px;min-width:16px;height:16px;padding:0 4px;box-sizing:border-box;border-radius:8px;background:rgba(0,0,0,.6);color:#fff;font:600 10px/16px var(--d-font);text-align:center}',
'#deck .dw-carried{display:flex;align-items:center;gap:10px;padding:2px 0}#deck .dw-carried::before,#deck .dw-carried::after{content:"";flex:1;height:1px;background:var(--d-border)}',
'#deck .dw-carried>span{display:inline-flex;align-items:center;gap:5px;color:var(--d-fg3);font-size:11px;white-space:nowrap}#deck .dw-carried>span svg *{stroke-width:1.6}#deck .dw-carried b{color:var(--d-fg2);font-weight:500}',
'#deck .dw-tprev{display:flex;flex-direction:column;gap:10px}#deck .dw-tprev>div{display:flex;align-items:center;gap:6px;color:var(--d-fg2);font:500 12px var(--d-font)}#deck .dw-tprev>div svg{color:var(--d-fg3)}',
'#deck .dw-tprev pre{margin:0;padding:14px;border:1px solid var(--d-border);border-radius:10px;background:var(--d-code);color:var(--d-term);font:12px/1.45 var(--d-mono);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-iblk{display:flex;flex-direction:column;gap:8px}#deck .dw-istrip{display:flex;flex-direction:column;align-items:flex-start;gap:8px}#deck .dw-istrip.right{align-items:flex-end;padding-left:72px}',
// A file's image: as large as its size (--w, --h, --r) and the layout's bounds let it be, before it loads.
'#deck .dw-istrip .dw-img{max-width:calc(100% - 2px)}#deck .dw-fimg{--mw:440px;--mh:260px;box-sizing:content-box;width:min(100% - 2px,var(--mw),var(--mh)*var(--r),var(--w)*1px);aspect-ratio:var(--r)}#deck .dw-fimg.gone{display:none}#deck .dw-fimg img:not([src]){visibility:hidden}',
'#deck .dw-fimg.tall{width:min(100% - 2px,278px,var(--w)*1px);height:min(var(--mh),var(--h)*1px);aspect-ratio:auto}#deck .dw-fimg.wide{width:min(100% - 2px,var(--mw),var(--w)*1px);height:min(80px,var(--h)*1px);aspect-ratio:auto}',
'#deck .dw-istrip .dw-fimg.tall img{object-fit:cover;object-position:top}#deck .dw-istrip .dw-fimg.wide img{object-fit:cover;object-position:left}#deck .dw-fimg.free{width:1px;height:1px;border-color:transparent;visibility:hidden;aspect-ratio:auto}',
'#deck .dw-istrip .dw-img img{object-fit:contain}#deck .dw-img.bad{display:inline-flex;align-items:center;gap:6px;padding:6px 8px;color:var(--d-fg3);font-size:11px;cursor:default}',
'#deck .dw-jump{position:absolute;right:22px;bottom:12px;z-index:5;display:flex;align-items:center;justify-content:center;width:32px;height:32px;padding:0;border:1px solid var(--d-border2);border-radius:50%;background:var(--d-raised);color:var(--d-fg);box-shadow:0 3px 10px rgba(0,0,0,.12)}html[data-appearance="dark"] #deck .dw-jump{box-shadow:0 3px 10px rgba(0,0,0,.42)}#deck .dw-jump[hidden]{display:none}#deck .dw-jump svg *{stroke-width:1.6}',
'#dw-viewer{position:fixed;inset:0;z-index:60;display:flex;align-items:center;justify-content:center;background:rgba(0,0,0,.78);cursor:zoom-out}#dw-viewer img{max-width:94vw;max-height:94vh;border-radius:6px}',
'#dw-viewer>button{position:fixed;top:max(12px,env(safe-area-inset-top));right:max(12px,env(safe-area-inset-right));display:flex;align-items:center;justify-content:center;width:40px;height:40px;padding:0;border:0;border-radius:50%;background:rgba(0,0,0,.55);color:#fff}',
'#dw-viewer>button svg *{fill:none;stroke:currentColor;stroke-width:1.4;stroke-linecap:round}',
'#dw-viewer>button+button{right:calc(max(12px,env(safe-area-inset-right)) + 48px)}#dw-viewer>button[hidden]{display:none}#dw-viewer>button{z-index:1;cursor:pointer}',
'#dw-viewer{overflow:hidden}#dw-viewer img{flex:none}#dw-viewer.over{cursor:grab}#dw-viewer.over.drag{cursor:grabbing}',
'#deck .dw-under{display:flex;align-items:center;justify-content:flex-end;gap:10px;min-height:16px;color:var(--d-fg3);font-size:10.5px;position:relative}',
'#deck .dw-under .err{color:var(--d-red)}',
// Under an answer (DeckAssistantChunkRow): the agent's name at the left, 引用 and 复制 at the right.
'#deck .dw-asst>.dw-under{justify-content:flex-start;gap:12px;padding-top:2px}#deck .dw-asst>.dw-under .sp{flex:1}',
'#deck .dw-under .who{font:500 11px var(--d-font);color:var(--d-fg3);opacity:0;transition:opacity .12s}#deck .dw-turn:hover .who{opacity:1}',
'#deck .dw-act{display:inline-flex;align-items:center;gap:4px;padding:0;border:0;background:none;color:var(--d-fg2);font:500 11px/1 var(--d-font);opacity:0;transition:opacity .12s}',
'#deck .dw-turn:hover .dw-act,#deck .dw-act.done{opacity:1}#deck .dw-act.done{color:var(--d-green)}',
'#deck .dw-queued{display:inline-flex;align-items:center;gap:4px;white-space:nowrap;transition:opacity .12s}',
'#deck .dw-user:hover .dw-queued.swap{opacity:0}#deck .dw-under .swap~.dw-acts{position:absolute;right:0}',
'#deck .dw-acts{display:inline-flex;gap:10px;align-items:center}',
// A command, an error, a notice.
'#deck .dw-cmd{display:flex;flex-direction:column;gap:5px;padding:8px 12px;border:1px solid var(--d-border);border-radius:9px;background:var(--d-code)}',
'#deck .dw-cmd>div{display:flex;align-items:baseline;gap:8px}#deck .dw-cmd .p{font:700 12px var(--d-mono);color:var(--d-fg3)}',
'#deck .dw-cmd .t{flex:1;min-width:0;font:12.2px/1.4 var(--d-mono);color:var(--d-fg2);user-select:text;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-wrap}#deck .dw-cmd .t.slash{font-weight:500}',
'#deck .dw-cmd .o{font-size:11.8px;line-height:1.45;color:var(--d-fg3);user-select:text;display:-webkit-box;-webkit-line-clamp:4;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-wrap}',
'#deck .dw-sys{display:flex;align-items:baseline;gap:9px;padding:9px 12px;border:1px solid color-mix(in srgb,var(--d-red) 32%,transparent);border-radius:9px;background:color-mix(in srgb,var(--d-red) 7%,transparent);font-size:12.5px;line-height:1.5;color:var(--d-fg)}',
'#deck .dw-sys>span{flex:1;min-width:0;user-select:text;white-space:pre-wrap}#deck .dw-sys>svg{color:var(--d-red);transform:translateY(1.5px)}',
'#deck .dw-notice{display:flex;align-items:center;gap:10px;padding:2px 0;color:var(--d-fg3);font:500 11px var(--d-font);white-space:nowrap}#deck .dw-notice::before,#deck .dw-notice::after{content:"";flex:1;height:1px;background:var(--d-border)}',
// An answer's remark and work (DeckChronologicalTurnStepsView, DeckInlineToolClusterView).
'#deck .dw-remark{position:relative;padding-left:10px;opacity:.84}#deck .dw-remark::before{content:"";position:absolute;left:0;top:3px;bottom:3px;width:2px;border-radius:1px;background:var(--d-border2)}',
'#deck .dw-work{position:relative;display:flex;flex-direction:column;gap:4px;padding:3px 0 3px 14px}',
'#deck .dw-work::before{content:"";position:absolute;left:5px;top:3px;bottom:3px;width:1.5px;border-radius:1px;background:var(--d-border2);opacity:.65}',
'#deck .dw-work.live::before{background:var(--d-accent);opacity:.5}',
'#deck .dw-step{display:flex;flex-direction:column;gap:5px;min-width:0}',
'#deck .dw-sh{display:flex;align-items:center;gap:7px;min-height:16px;padding:2.5px 0;border:0;background:none;text-align:left;width:100%;color:var(--d-fg2);font:12px/16px var(--d-font);cursor:default}',
'#deck .dw-sh>svg{width:14px;color:var(--d-fg3)}#deck .dw-sh.live>svg{color:var(--d-accent)}#deck .dw-sh.err>svg{color:var(--d-red)}',
'#deck .dw-sh .nm{flex:0 0 auto;font-weight:600}',
'#deck .dw-sh .pv{flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-sh .sj{flex:0 1 auto;min-width:0;display:inline-flex;gap:5px;align-items:baseline;overflow:hidden;white-space:nowrap}',
'#deck .dw-sh .sj .f{font:500 11.5px var(--d-mono);color:var(--d-fg2);flex:0 0 auto;max-width:100%;overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-sh .sj .dir{font:10.5px var(--d-mono);color:var(--d-fg3);min-width:0;overflow:hidden;text-overflow:ellipsis;direction:rtl;text-align:left}',
'#deck .dw-sh .sj .cm{font:11.5px var(--d-mono);color:var(--d-fg3);overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-sh .sj .fs{font:500 11.5px var(--d-font);color:var(--d-fg2)}',
'#deck .dw-sh a.sj:hover .f,#deck .dw-sh a.sj:hover .cm{text-decoration:underline}',
'#deck .dw-sh .rs{flex:0 0 auto;font:10.5px var(--d-mono);color:var(--d-fg3)}',
'#deck .dw-sh .ad{flex:0 0 auto;display:inline-flex;gap:4px;font:500 10.5px var(--d-mono)}#deck .dw-sh .ad .a{color:var(--d-green)}#deck .dw-sh .ad .r{color:var(--d-red)}',
'#deck .dw-sh .sp{flex:1 1 4px;min-width:4px}#deck .dw-sh .pv+.sp{flex:0 0 4px}',
'#deck .dw-sh .du{flex:0 0 auto;font:10px var(--d-mono);color:var(--d-fg3)}',
'#deck .dw-badge{flex:0 0 auto;padding:1.5px 5px;border-radius:8px;font:500 10px/1.2 var(--d-mono)}#deck .dw-badge.ok{color:var(--d-green);background:color-mix(in srgb,var(--d-green) 12%,transparent)}#deck .dw-badge.bad{color:var(--d-red);background:color-mix(in srgb,var(--d-red) 12%,transparent)}',
'#deck .dw-sh .cv{flex:0 0 auto;color:var(--d-fg3)}',
'#deck .dw-sb{position:relative;display:flex;flex-direction:column;gap:6px;padding-left:21px;min-width:0}#deck .dw-sb::before{content:"";position:absolute;left:6.5px;top:1px;bottom:1px;width:1px;background:var(--d-border)}',
'#deck .dw-tb{display:flex;flex-direction:column;gap:4px;padding-left:21px;min-width:0}',
'#deck .dw-tb .end{align-self:flex-end;padding:0;border:0;background:none;color:var(--d-accent);font:500 10.5px var(--d-font)}',
'#deck .dw-out{margin:0;padding:8px 10px;border:1px solid var(--d-border);border-radius:8px;background:var(--d-code);font:11.3px/1.55 var(--d-mono);color:var(--d-term);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-wait{padding:3px 0;border:0;background:none;color:var(--d-fg3);font:11.5px/1.4 var(--d-font);text-align:left;animation:dw-late 0s .25s both}#deck button.dw-wait{color:var(--d-red)}@keyframes dw-late{from{visibility:hidden}to{visibility:visible}}',
'#deck .dw-out.err,#deck .dw-shell.err{border-color:color-mix(in srgb,var(--d-red) 45%,transparent)}',
'#deck .dw-detail{margin:0;font:11.5px/1.45 var(--d-mono);color:var(--d-fg2);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-shell{border:1px solid var(--d-border);border-radius:8px;background:var(--d-code);overflow:hidden}',
'#deck .dw-shell>div{display:flex;gap:6px;padding:7px 10px;font:500 11.3px/1.55 var(--d-mono);color:var(--d-fg2);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}#deck .dw-shell>div>b{color:var(--d-fg3);font-weight:500}',
'#deck .dw-shell>pre{margin:0;padding:8px 10px;border-top:1px solid var(--d-border);font:11.3px/1.55 var(--d-mono);color:var(--d-term);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-ansi-b{font-weight:600}#deck .dw-ansi-i{font-style:italic}#deck .dw-ansi-u{text-decoration:underline}',
'#deck .dw-fold{align-self:flex-start;display:inline-flex;align-items:center;gap:6px;padding:2px 0;border:0;background:none;color:var(--d-accent);font:500 11.2px/1 var(--d-font)}',
// A diff (DeckToolDiffView).
'#deck .dw-diff{border:1px solid var(--d-border);border-radius:7px;overflow:hidden;background:var(--d-code)}',
'#deck .dw-diff .hd{display:flex;align-items:center;gap:6px;padding:5px 9px;background:var(--d-codeh);border-bottom:1px solid var(--d-border);font:500 10.8px var(--d-mono);color:var(--d-fg2)}#deck .dw-diff .hd span:first-child{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;direction:rtl;text-align:left}',
'#deck .dw-diff .hd .ad{display:inline-flex;gap:4px;font-size:10px}#deck .dw-diff .hd .a{color:var(--d-green)}#deck .dw-diff .hd .r{color:var(--d-red)}',
'#deck .dw-dl{display:flex;align-items:baseline;padding:1.5px 0;font:11.2px/1.4 var(--d-mono);color:rgba(var(--d-fg-rgb),.78)}#deck .dw-dl.plain{padding-left:4px}',
'#deck .dw-dl.add{background:var(--d-dadd);color:var(--d-fg)}#deck .dw-dl.del{background:var(--d-ddel);color:var(--d-fg)}',
'#deck .dw-dl .g{flex:0 0 auto;display:inline-flex;padding-right:4px;font-size:10px;color:var(--d-fg3);opacity:.8}#deck .dw-dl .g span{display:inline-block;text-align:right}',
'#deck .dw-dl .m{flex:0 0 14px;text-align:center;font-weight:600;font-size:11px;color:var(--d-fg3)}#deck .dw-dl.add .m{color:var(--d-green)}#deck .dw-dl.del .m{color:var(--d-red)}',
'#deck .dw-dl .x{flex:1;min-width:0;padding-right:8px;white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck .dw-dsep{padding:2px 8px;font:10.5px var(--d-mono);color:color-mix(in srgb,var(--d-accent) 80%,transparent);background:color-mix(in srgb,var(--d-accent) 6%,transparent)}',
'#deck .dw-detail+.dw-dfoot{background:none}#deck .dw-dfoot{display:flex;align-items:center;justify-content:center;gap:5px;width:100%;padding:5px 0;border:0;background:var(--d-codeh);color:var(--d-accent);font:500 10.8px var(--d-font)}#deck div.dw-dfoot{color:var(--d-fg3);font-weight:400}',
// To-dos (DeckToolTodoListView), a subagent's steps (DeckSubagentStepsView).
'#deck .dw-todos{display:flex;flex-direction:column;gap:4px;padding:8px 10px;border:1px solid color-mix(in srgb,var(--d-border) 85%,transparent);border-radius:7px;background:color-mix(in srgb,var(--d-card) 75%,transparent)}',
'#deck .dw-todos>div{display:flex;align-items:baseline;gap:7px;font-size:12px;line-height:1.4;color:var(--d-fg2)}#deck .dw-todos>div>svg{transform:translateY(1.5px);color:var(--d-fg3)}',
'#deck .dw-todos .completed{color:var(--d-fg3)}#deck .dw-todos .completed span{text-decoration:line-through}#deck .dw-todos .completed svg{color:var(--d-green)}#deck .dw-todos .in_progress{font-weight:500}#deck .dw-todos .in_progress svg{color:var(--d-accent)}',
'#deck .dw-sub{position:relative;display:flex;flex-direction:column;gap:4px;padding-left:10px}#deck .dw-sub::before{content:"";position:absolute;left:0;top:0;bottom:0;width:1.5px;background:var(--d-border)}',
'#deck .dw-sub .hd{font:600 10.5px var(--d-font);color:var(--d-fg3)}',
'#deck .dw-sub .tx{font-size:11.5px;line-height:1.4;color:var(--d-fg3);display:-webkit-box;-webkit-line-clamp:3;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-wrap;user-select:text}#deck .dw-sub .tx.thinking{font-style:italic}#deck .dw-sub .tx.text{color:var(--d-fg2);-webkit-line-clamp:8}',
// The end of the conversation (liveWorkingStrip), "加载更早的记录" (DeckEarlierTurnsButton).
'#deck .dw-live{display:flex;align-items:center;gap:7px;padding:5.5px 0 5.5px 14px;font-size:12px;color:var(--d-fg2)}#deck .dw-live svg{width:14px;color:var(--d-fg3)}#deck .dw-live.retry,#deck .dw-live.retry svg{color:var(--d-amber)}#deck .dw-live .t{font:10.5px var(--d-mono);color:var(--d-fg3);font-variant-numeric:tabular-nums}',
'#deck .dw-earlier{align-self:center;display:inline-flex;align-items:center;gap:6px;height:26px;padding:0 12px;border:1px solid var(--d-border);border-radius:13px;background:none;color:var(--d-fg2);font:12px var(--d-font)}',
'#deck .dw-earlier:hover:not(:disabled){background:var(--d-hover);color:var(--d-fg)}#deck .dw-earlier:disabled{color:var(--d-fg3)}',
// The goal (DeckGoalBannerView).
'#deck .dw-goal{position:relative;display:flex;flex-direction:column;gap:6px;padding:8px 12px;border:1px solid var(--d-border);border-radius:10px;background:var(--d-raised)}',
'#deck .dw-goal::before{content:"";position:absolute;left:5px;top:7px;bottom:7px;width:3px;border-radius:1.5px;background:var(--d-gc)}',
'#deck .dw-goal .h{display:flex;align-items:center;gap:7px;color:var(--d-gc);font:600 11.5px/16px var(--d-font)}',
'#deck .dw-goal .h .dur{padding:1.5px 6px;border-radius:8px;background:var(--d-pill);color:var(--d-fg3);font:500 10.5px/1.2 var(--d-mono)}',
'#deck .dw-goal .h .sp{flex:1}#deck .dw-goal .h button{display:inline-flex;align-items:center;padding:0;border:0;background:none;color:var(--d-fg3)}',
'#deck .dw-goal .h button.res{padding:3px 8px;border-radius:10px;background:var(--d-accent-soft);color:var(--d-accent);font:500 11px var(--d-font)}',
'#deck .dw-goal .o{color:var(--d-fg2);font-size:12px;line-height:1.45;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-wrap}',
'#deck .dw-goal.open .o{display:block}',
// What the agent runs apart from its turn (DeckBackgroundWorkStrip): under the working strip or alone.
'#deck .dw-end{display:flex;flex-direction:column}',
'#deck .dw-bg{display:flex;flex-direction:column;gap:4px;padding:5px 0}#deck .dw-bg.alongside{padding:0}',
'#deck .dw-bg .hd{display:flex;align-items:center;gap:7px;padding:2px 0 2px 14px;color:var(--d-fg2);font:500 12px/16px var(--d-font)}',
'#deck .dw-bg.alongside .hd{padding:1px 0 1px 14px;color:var(--d-fg3);font-weight:400;font-size:11.5px}',
'#deck .dw-bg .hd>svg{width:14px;color:var(--d-fg3)}#deck .dw-bg .hd .lb{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-bg .hd .t{flex:0 0 auto;font:10.5px var(--d-mono);color:var(--d-fg3);font-variant-numeric:tabular-nums}',
'#deck .dw-bgr{display:flex;align-items:center;gap:7px;width:100%;padding:2.5px 6px 2.5px 21px;border:0;border-radius:6px;background:none;text-align:left;color:var(--d-fg3);font:11.5px/15px var(--d-font)}',
'#deck button.dw-bgr{cursor:pointer}#deck button.dw-bgr:hover{background:var(--d-hover)}#deck button.dw-bgr:active{background:var(--d-sel)}',
'#deck .dw-bgr>svg{width:16px}#deck .dw-bgr>svg.ag{color:var(--d-accent)}#deck .dw-bgr .br{flex:0 0 16px;font:11px var(--d-mono);text-align:center}',
'#deck .dw-bgr .nm{min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}#deck button.dw-bgr .nm{color:var(--d-fg2)}',
'#deck .dw-bgr .kd{flex:0 0 auto;font-size:10px}#deck .dw-bgr .sp{flex:1 1 6px;min-width:6px}',
'#deck .dw-bg .more{padding-left:37px;font-size:11px;color:var(--d-fg3)}',
'#deck .dw-sub .hd{display:flex;align-items:center;gap:8px}#deck .dw-sub .hd a{display:inline-flex;align-items:center;gap:2px;color:var(--d-accent);font:500 10.5px var(--d-font);cursor:pointer}#deck .dw-sub .hd a:hover{text-decoration:underline}',
// A subagent's whole conversation, read-only, over the window (DeckSubagentTranscriptView).
'#deck>.dw-sheet{position:absolute;inset:0;z-index:40;display:flex;align-items:flex-start;justify-content:center;padding:0 20px 20px;background:rgba(0,0,0,.18)}',
'#deck>.dw-sheet>div{position:relative;display:flex;flex-direction:column;width:min(820px,100%);height:min(700px,100%);min-height:min(480px,100%);border:1px solid var(--d-border);border-top:0;border-radius:0 0 12px 12px;background:var(--d-canvas);box-shadow:0 16px 48px rgba(0,0,0,.22);overflow:hidden}',
'#deck>.dw-sheet .sh{flex:0 0 auto;display:flex;align-items:center;gap:10px;padding:12px 18px;border-bottom:1px solid var(--d-border)}',
'#deck>.dw-sheet .tile{flex:0 0 26px;display:flex;align-items:center;justify-content:center;width:26px;height:26px;border-radius:7px;background:var(--d-accent-soft);color:var(--d-accent)}',
'#deck>.dw-sheet .tt{flex:1;min-width:0;display:flex;flex-direction:column;gap:2px}#deck>.dw-sheet .tt b{font:600 13.5px/17px var(--d-font);color:var(--d-fg);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}#deck>.dw-sheet .tt span{font-size:11px;color:var(--d-fg3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'#deck>.dw-sheet .pill{flex:0 0 auto;display:inline-flex;align-items:center;gap:5px;padding:3px 8px;border-radius:10px;background:color-mix(in srgb,var(--d-pc) 13%,transparent);color:var(--d-pc);font:600 10.5px/1.2 var(--d-font)}#deck>.dw-sheet .pill i{width:6px;height:6px;border-radius:50%;background:var(--d-pc)}',
'#deck>.dw-sheet .x{flex:0 0 24px;display:flex;align-items:center;justify-content:center;width:24px;height:24px;padding:0;border:0;border-radius:50%;background:var(--d-hover);color:var(--d-fg2)}',
'#deck>.dw-sheet .sc{flex:1;min-height:0;overflow-y:auto;position:relative}#deck>.dw-sheet .sc>div{display:flex;flex-direction:column;gap:18px;padding:18px 24px 30px}',
'#deck>.dw-sheet .task{display:flex;flex-direction:column;gap:6px;padding:10px 12px;border:1px solid var(--d-border);border-radius:10px;background:var(--d-bubble)}',
'#deck>.dw-sheet .task>div{display:flex;align-items:center;justify-content:space-between;font:600 10.5px var(--d-font);color:var(--d-fg3)}#deck>.dw-sheet .task>div button{padding:0;border:0;background:none;color:var(--d-accent);font:500 10.5px var(--d-font)}',
'#deck>.dw-sheet .task>p{margin:0;font-size:12.5px;line-height:1.55;color:var(--d-fg2);white-space:pre-wrap;overflow-wrap:anywhere;user-select:text;display:-webkit-box;-webkit-line-clamp:6;-webkit-box-orient:vertical;overflow:hidden}#deck>.dw-sheet .task.open>p{display:block}',
'#deck>.dw-sheet .note{font-size:12px;color:var(--d-fg3)}',
'#deck>.dw-sheet .msg{align-self:flex-end;margin-left:72px;padding:8px 12px;border-radius:13px;background:var(--d-bubble);font-size:13px;line-height:1.5;white-space:pre-wrap;overflow-wrap:anywhere;user-select:text}',
'#deck>.dw-sheet .down{position:absolute;right:14px;bottom:14px;display:flex;align-items:center;justify-content:center;width:26px;height:26px;padding:0;border:1px solid var(--d-border);border-radius:50%;background:var(--d-raised);color:var(--d-fg2)}'
].join('\n');
// SF Symbols, drawn in a 12-unit box (Deck's icons).
var GL={
  brain:'<path d="M5 2.2a2 2 0 0 0-3 1.6 2 2 0 0 0-.6 3.3A2 2 0 0 0 4 9.8a1.8 1.8 0 0 0 2 .5V2.6A1.8 1.8 0 0 0 5 2.2zM7 2.2a2 2 0 0 1 3 1.6 2 2 0 0 1 .6 3.3A2 2 0 0 1 8 9.8a1.8 1.8 0 0 1-2 .5"/>',
  terminal:'<rect x="1" y="2" width="10" height="8" rx="1.6"/><path d="M3.3 4.6l1.6 1.4-1.6 1.4M6.2 7.6h2.4"/>',
  'doc.text':'<path d="M3 1.2h4l2.4 2.4v7.2H3z"/><path d="M4.6 5.6h3M4.6 7.6h3"/>',
  'doc.badge.plus':'<path d="M3 1.2h4l2.4 2.4v7.2H3z"/><path d="M6.2 5v3.6M4.4 6.8H8"/>',
  'pencil.line':'<path d="M7.6 1.8l1.8 1.8-5.4 5.4-2.4.6.6-2.4z"/><path d="M6 10.6h4.6"/>',
  magnifyingglass:'<circle cx="5" cy="5" r="3.4"/><path d="M7.6 7.6l3 3"/>',
  globe:'<circle cx="6" cy="6" r="4.8"/><path d="M1.2 6h9.6M6 1.2c1.6 1.4 1.6 8.2 0 9.6M6 1.2c-1.6 1.4-1.6 8.2 0 9.6"/>',
  sparkles:'<path d="M5 1.5l.9 2.6 2.6.9-2.6.9L5 8.5l-.9-2.6L1.5 5l2.6-.9zM9 7l.5 1.5L11 9l-1.5.5L9 11l-.5-1.5L7 9l1.5-.5z"/>',
  checklist:'<path d="M1.5 3l1 1 1.6-1.8M1.5 7.4l1 1 1.6-1.8M5.8 3.4h4.7M5.8 7.8h4.7"/>',
  'wrench.and.screwdriver':'<path d="M7.6 1.4a2.6 2.6 0 0 0-2.4 3.5L1.6 8.5a1.1 1.1 0 0 0 1.6 1.6L6.8 6.6a2.6 2.6 0 0 0 3.5-2.4L8.9 5.6 7.4 5.1 6.9 3.6z"/>',
  'puzzlepiece.extension':'<path d="M2 4h2a1.2 1.2 0 1 1 2.4 0h2v2a1.2 1.2 0 1 1 0 2.4v2H2z"/>',
  clock:'<circle cx="6" cy="6" r="4.6"/><path d="M6 3.4V6l1.8 1.2"/>',
  'questionmark.bubble':'<path d="M2 2h8v6H5.5L3 10V8H2z"/><path d="M5 4.2a1 1 0 1 1 1.4.9c-.4.2-.4.5-.4.9"/>',
  target:'<circle cx="6" cy="6" r="4.6"/><circle cx="6" cy="6" r="2.2"/><circle class="f" cx="6" cy="6" r=".8"/>',
  'stop.circle':'<circle cx="6" cy="6" r="4.6"/><rect x="4.2" y="4.2" width="3.6" height="3.6" rx=".6"/>',
  'chevron.left.forwardslash.chevron.right':'<path d="M3.6 3.4L1.4 6l2.2 2.6M8.4 3.4L10.6 6 8.4 8.6M6.9 2.4L5.1 9.6"/>',
  book:'<path d="M6 3C4.8 2.1 3 1.9 1.4 2.2v7.2C3 9.1 4.8 9.3 6 10.2c1.2-.9 3-1.1 4.6-.8V2.2C9 1.9 7.2 2.1 6 3zM6 3v7.2"/>',
  paperplane:'<path d="M1.2 5.6l9.6-4.2-3.6 9.4-1.8-3.6z"/><path d="M5.4 7.2l5.4-5.8"/>',
  photo:'<rect x="1.2" y="2.2" width="9.6" height="7.6" rx="1.4"/><circle cx="4.2" cy="4.8" r=".9"/><path d="M1.6 9l3-3 2.4 2.2 1.4-1.2 2.2 2"/>',
  'chevron.right':'<path d="M4.4 2.6L7.8 6 4.4 9.4"/>','chevron.down':'<path d="M2.6 4.4L6 7.8l3.4-3.4"/>','chevron.up':'<path d="M2.6 7.6L6 4.2l3.4 3.4"/>',
  'ellipsis.circle':'<circle cx="6" cy="6" r="4.6"/><circle class="f" cx="4" cy="6" r=".6"/><circle class="f" cx="6" cy="6" r=".6"/><circle class="f" cx="8" cy="6" r=".6"/>',
  'chevron.up.circle':'<circle cx="6" cy="6" r="4.6"/><path d="M4.2 6.9L6 5.1l1.8 1.8"/>',
  'doc.on.doc':'<rect x="4" y="4" width="6.4" height="6.4" rx="1.2"/><path d="M8 4V2.8A1.2 1.2 0 0 0 6.8 1.6H2.8A1.2 1.2 0 0 0 1.6 2.8v4A1.2 1.2 0 0 0 2.8 8H4"/>',
  checkmark:'<path d="M2.4 6.3l2.4 2.4 4.8-5"/>',
  'exclamationmark.triangle.fill':'<path class="f" d="M6 1.2c.4 0 .7.2.9.5l4.3 7.6c.4.7-.1 1.5-.9 1.5H1.7c-.8 0-1.3-.8-.9-1.5l4.3-7.6c.2-.3.5-.5.9-.5z"/><path d="M6 4.4v2.6" style="stroke:var(--d-canvas)"/><circle cx="6" cy="8.6" r=".55" style="fill:var(--d-canvas);stroke:none"/>',
  'arrow.up':'<path d="M6 10.4V1.8M2.6 5.2L6 1.8l3.4 3.4"/>',ellipsis:'<circle class="f" cx="2.6" cy="6" r=".8"/><circle class="f" cx="6" cy="6" r=".8"/><circle class="f" cx="9.4" cy="6" r=".8"/>',
  'checkmark.circle.fill':'<circle class="f" cx="6" cy="6" r="5"/><path d="M3.8 6.1l1.5 1.5 2.9-3" style="stroke:var(--d-canvas)"/>',
  'circle.inset.filled':'<circle cx="6" cy="6" r="4.6"/><circle class="f" cx="6" cy="6" r="2.6"/>',circle:'<circle cx="6" cy="6" r="4.6"/>',
  'quote.opening':'<path class="f" d="M2 7.2C2 5 3 3.4 5 2.6l.4.7C4.2 3.9 3.7 4.8 3.7 5.6h1.5v3.2H2zM6.8 7.2c0-2.2 1-3.8 3-4.6l.4.7C9 3.9 8.5 4.8 8.5 5.6H10v3.2H6.8z"/>',
  'pause.circle.fill':'<circle class="f" cx="6" cy="6" r="5"/><path d="M4.9 4.1v3.8M7.1 4.1v3.8" style="stroke:var(--d-raised)"/>',
  xmark:'<path d="M3 3l6 6M9 3L3 9"/>',
  'wifi.exclamationmark':'<path d="M1.4 4.6a6.6 6.6 0 0 1 7.4-1.4M3.2 6.6a4 4 0 0 1 3.4-1.2M5 8.6a1.6 1.6 0 0 1 1.2-.4"/><path d="M10 4.4v3.4"/><circle class="f" cx="10" cy="9.6" r=".6"/>',
  'arrow.up.left.and.arrow.down.right':'<path d="M7 5l3.4-3.4M7.8 1.6h2.6v2.6M5 7l-3.4 3.4M4.2 10.4H1.6V7.8"/>',
  'arrow.down.right.and.arrow.up.left':'<path d="M10.4 1.6L7 5M7 2.4V5h2.6M1.6 10.4L5 7M5 9.6V7H2.4"/>',
  'arrow.triangle.branch':'<path d="M6 10.8V6.6L2.6 2.4M6 6.6l3.4-4.2M2.3 4.7V2.1h2.6M9.7 4.7V2.1H7.1"/>',
  'checkmark.circle':'<circle cx="6" cy="6" r="4.6"/><path d="M4 6.1l1.4 1.4L8.1 4.7"/>',
  'circle.dotted':'<circle cx="6" cy="6" r="4.6" stroke-dasharray="1.1 1.7"/>',
  'arrow.up.right':'<path d="M3.6 8.4l4.8-4.8M4.6 3.6h3.8v3.8"/>','arrow.left.arrow.right':'<path d="M1.6 4.2h8.8M8.4 2.2l2 2-2 2M10.4 7.8H1.6M3.6 5.8l-2 2 2 2"/>','arrow.down':'<path d="M6 1.6v8.6M2.6 6.8L6 10.2l3.4-3.4"/>'
};
function ic(name,size){var w=document.createElement('span');w.innerHTML='<svg width="'+(size||11)+'" height="'+(size||11)+'" viewBox="0 0 12 12" aria-hidden="true">'+(GL[name]||GL['wrench.and.screwdriver'])+'</svg>';return w.firstChild;}
function trim(s){return String(s==null?'':s).trim();}

// ── Markdown (DeckMarkdownParser): blocks as Deck parses them ──
function isRule(l){var c=l.replace(/ /g,'');return c.length>=3&&(/^-+$/.test(c)||/^\*+$/.test(c)||/^_+$/.test(c));}
function heading(l){var m=/^(#{1,6}) (.*)$/.exec(l);if(!m)return null;var t=m[2].trim();return t?{level:m[1].length,text:t}:null;}
function isSep(l){return l.indexOf('|')>=0&&l.indexOf('-')>=0&&/^[|\-: \t]+$/.test(l);}
function row(l){var w=l.trim();if(w[0]==='|')w=w.slice(1);if(w[w.length-1]==='|')w=w.slice(0,-1);return w.split('|').map(function(c){return c.trim();});}
function bullet(raw){var s=raw.replace(/^[ \t]+/,'');var m=/^([-*+•]) /.exec(s);return m?s.slice(2).trim():null;}
function ordered(raw){var s=raw.replace(/^[ \t]+/,'');var m=/^(\d{1,4})[.)] /.exec(s);return m?{n:+m[1],text:s.slice(m[0].length).trim()}:null;}
function blocks(md){
  var lines=String(md||'').replace(/\r\n?/g,'\n').split('\n'),out=[],i=0;
  while(i<lines.length){
    var raw=lines[i],line=raw.trim();
    if(!line){i++;continue;}
    if(/^(```|~~~)/.test(line)){
      var ch=line[0],fence=/^(`+|~+)/.exec(line)[1],lang=line.slice(fence.length).trim(),code=[];i++;
      while(i<lines.length){var c=lines[i].trim();if(c.indexOf(fence)===0&&!c.slice(fence.length).trim()){i++;break;}code.push(lines[i]);i++;}
      out.push({k:'code',lang:lang,code:code.join('\n')});continue;
    }
    var h=heading(line);if(h){out.push({k:'h',level:h.level,text:h.text});i++;continue;}
    if(isRule(line)){out.push({k:'hr'});i++;continue;}
    if(line[0]==='>'){var q=[];while(i<lines.length){var t=lines[i].trim();if(t[0]!=='>')break;var c2=t.slice(1);if(c2[0]===' ')c2=c2.slice(1);q.push(c2);i++;}out.push({k:'bq',text:q.join('\n')});continue;}
    if(i+1<lines.length&&line.indexOf('|')>=0&&isSep(lines[i+1].trim())){
      var head=row(line),rows=[];i+=2;
      while(i<lines.length){var r=lines[i].trim();if(!r||r.indexOf('|')<0)break;var cells=row(r);while(cells.length<head.length)cells.push('');rows.push(cells.slice(0,head.length));i++;}
      out.push({k:'table',head:head,rows:rows});continue;
    }
    var b=bullet(raw);
    if(b!=null){var items=[b];i++;
      while(i<lines.length){var nr=lines[i],nt=nr.trim();if(!nt)break;var nb=bullet(nr);
        if(nb!=null){items.push(nb);i++;}else if(/^(  |\t)/.test(nr)&&!ordered(nr)&&nt.indexOf('```')!==0){items[items.length-1]+=' '+nt;i++;}else break;}
      out.push({k:'ul',items:items});continue;
    }
    var o=ordered(raw);
    if(o){var its=[o];i++;
      while(i<lines.length){var nr2=lines[i],nt2=nr2.trim();if(!nt2)break;var no=ordered(nr2);
        if(no){its.push(no);i++;}else if(/^(  |\t)/.test(nr2)&&bullet(nr2)==null&&nt2.indexOf('```')!==0){its[its.length-1].text+=' '+nt2;i++;}else break;}
      out.push({k:'ol',items:its});continue;
    }
    var para=[line];i++;
    while(i<lines.length){var pr=lines[i],pt=pr.trim();
      if(!pt||/^(```|~~~|>)/.test(pt)||heading(pt)||isRule(pt)||bullet(pr)!=null||ordered(pr)||(i+1<lines.length&&pt.indexOf('|')>=0&&isSep(lines[i+1].trim())))break;
      para.push(pt);i++;}
    out.push({k:'p',text:para.join('\n')});
  }
  return out;
}
// Inline Markdown as Deck's AttributedString shows it: code, strong, emphasis, strikethrough,
// links, and web addresses or file paths in code made links (DeckMarkdownLinks).
var INLINE=/(`+)([\s\S]*?[^`])\1(?!`)|\*\*(?=\S)([\s\S]*?\S)\*\*|__(?=\S)([\s\S]*?\S)__|~~(?=\S)([\s\S]*?\S)~~|\*(?=[^\s*])([^*]*?[^\s*])\*|(^|[^\w])_(?=[^\s_])([^_]*?[^\s_])_(?!\w)|\[([^\]]+)\]\(([^)\s]+)\)|((?:https?:\/\/|www\.)[^\s<>()]+[^\s<>().,;:!?'"，。、）])|!\[([^\]\n]*)\]\(\s*(<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\s*\)/g;
var PATHLIKE=/^(~|\.{1,2}|[\w.-]+)?\/?[\w.@+-]+(\/[\w.@+-]+)*\.[A-Za-z0-9]{1,8}(:\d+(:\d+)?)?$/;
// A code span that names a file (DeckPreviewTarget.looksLikePath): no spaces, and a known file
// ending, a well-known file name, or an absolute or home path with a folder in it.
var FILE_EXTS=new Set('swift m mm h hpp c cc cpp rs go py rb php java kt kts js jsx mjs cjs ts tsx vue svelte css scss less html htm md mdx markdown txt log json jsonl yml yaml toml ini cfg conf xml plist csv tsv sql sh bash zsh fish lock gradle env xcconfig pbxproj entitlements strings storyboard xib ipynb proto graphql dockerfile makefile cmake lua dart scala cs fs ex exs erl zig png jpg jpeg gif webp heic tiff tif bmp ico svg pdf'.split(' '));
function looksLikePath(raw){
  var t=trim(raw);if(t.length<3||t.length>400||/\s/.test(t)||t.indexOf('://')>=0||t[0]==='-')return false;
  var path=previewPath(t);if(!path||/\/$/.test(path))return false;
  var name=path.slice(path.lastIndexOf('/')+1),dot=name.lastIndexOf('.'),ext=dot>0?name.slice(dot+1).toLowerCase():'',stem=dot>0?name.slice(0,dot):name;
  if(ext&&FILE_EXTS.has(ext)&&/[\p{L}\p{N}_]/u.test(stem))return true;
  if(['Makefile','Dockerfile','Package.swift','Podfile','Gemfile','README'].indexOf(name)>=0)return true;
  return (path[0]==='/'||path.indexOf('~/')===0)&&path.slice(1).indexOf('/')>=0;
}
function webURL(s){s=trim(s);if(/^https?:\/\/\S+$/i.test(s))return s;if(/^www\.\S+\.\S+$/i.test(s))return 'https://'+s;return null;}
function inline(text,into){
  var re=new RegExp(INLINE.source,'g'),m,at=0;
  while((m=re.exec(text))){
    if(m.index>at)into.appendChild(document.createTextNode(text.slice(at,m.index)));
    if(m[1]){var code=el('code',null,m[2]),u=webURL(m[2]);
      if(u)into.appendChild(link(code,u));else if(looksLikePath(m[2]))into.appendChild(link(code,null,m[2]));else into.appendChild(code);}
    else if(m[3]||m[4])into.appendChild(inline(m[3]||m[4],el('strong')));
    else if(m[5])into.appendChild(inline(m[5],el('del')));
    else if(m[6])into.appendChild(inline(m[6],el('em')));
    else if(m[8]){if(m[7])into.appendChild(document.createTextNode(m[7]));into.appendChild(inline(m[8],el('em')));}
    else if(m[9]){var href=webURL(m[10]);into.appendChild(href?link(inline(m[9],el('span')),href):(PATHLIKE.test(m[10])?link(inline(m[9],el('span')),null,m[10]):inline(m[9],el('span'))));}
    else if(m[11])into.appendChild(link(document.createTextNode(m[11]),webURL(m[11])));
    // A Markdown image: its description, or its path; the image is under the block.
    else if(m[13]){var src=m[13].replace(/^<|>$/g,''),about=el('span',null,trim(m[12])||src),web=webURL(src);into.appendChild(web?link(about,web):IMG_EXT.test(src)?link(about,null,src):about);}
    at=re.lastIndex;
  }
  if(at<text.length)into.appendChild(document.createTextNode(text.slice(at)));
  return into;
}
// A link in a reply: a web address opens in a new tab; a file path names the file (Deck previews
// it in its side panel). Deck mode's chrome may take the click (`linkClick`).
function link(content,href,path){
  var a=el('a');a.appendChild(content);
  if(href){a.href=href;a.target='_blank';a.rel='noopener noreferrer';a.setAttribute('data-deck-link',href);}
  else{a.setAttribute('data-deck-path',path);a.title=path;}
  return a;
}
// `named`: the image files of `pane`'s computer the text names, as the server found them (namedImage).
function markdown(src,pane,named){
  var box=el('div','dw-md'),files=(named||[]).slice();
  blocks(src).forEach(function(b){
    var n;
    if(b.k==='p')n=inline(b.text,el('p'));
    else if(b.k==='h')n=inline(b.text,el('div','h h'+Math.min(4,b.level)));
    else if(b.k==='code')n=codeBlock(b.lang,b.code);
    else if(b.k==='ul'){n=el('div','ul');b.items.forEach(function(t){var li=el('div','li');li.appendChild(el('i'));li.appendChild(inline(t,el('span')));n.appendChild(li);});}
    else if(b.k==='ol'){n=el('div','ol');b.items.forEach(function(t){var li=el('div','li');li.appendChild(el('b',null,t.n+'.'));li.appendChild(inline(t.text,el('span')));n.appendChild(li);});}
    else if(b.k==='bq')n=inline(b.text,el('div','bq'));
    else if(b.k==='table')n=table(b.head,b.rows);
    else n=el('hr');
    // The images the block names, under it (not for code blocks; a table's files, but no web ones).
    var text=b.k==='p'||b.k==='h'||b.k==='bq'?b.text:b.k==='ul'?b.items.join('\n'):b.k==='ol'?b.items.map(function(x){return x.text;}).join('\n'):b.k==='table'?b.head.concat.apply(b.head,b.rows).join('\n'):null;
    var here=text!=null?files.filter(function(f){return text.indexOf(f.path)>=0;}):[],strip=text!=null?imageStrip(text,pane,false,here,b.k==='table'):null;
    if(here.length)files=files.filter(function(f){return here.indexOf(f)<0;});
    if(strip){var w=el('div','dw-iblk');w.appendChild(n);w.appendChild(strip);n=w;}
    box.appendChild(n);
  });
  // One whose path the blocks do not have as written.
  if(files.length)box.appendChild(imageStrip('',pane,false,files));
  return box;
}

// ── Images a text names (DeckInlineImages): web addresses of images and Markdown images, at most 6
// per block, found here; files, which the server finds, looks up and gives an id (`named`: {path,
// id, w, h}, web_terminal_deck_images.rs), so the page never asks for a path. A click enlarges one. ──
var IMG_EXT=/\.(png|jpe?g|gif|webp|heic|heif|bmp|tiff?)$/i,IMG_CH='[^\\s`\'"()<>\\[\\]，。；：！？（）、]';
var BARE_URL=new RegExp('https?://'+IMG_CH+'+?\\.(?:png|jpe?g|gif|webp|heic|heif|bmp|tiff?)(?:\\?'+IMG_CH+'*)?(?![\\w/])','gi');
// DeckPreviewTarget.parse: a file:// address, "#L12", or up to two trailing ":line:column" off.
function previewPath(t){
  if(/^file:\/\//i.test(t)){try{var u=new URL(t);t=u.pathname+(u.hash||'');}catch(_e){}}
  var h=t.lastIndexOf('#L');if(h>=0&&/^#L\d+/.test(t.slice(h)))return t.slice(0,h);
  var parts=t.split(':'),n=0;while(parts.length>1&&n<2&&/^\d+$/.test(parts[parts.length-1])){parts.pop();n++;}
  return parts.join(':');
}
function webImage(raw,mdImage){
  var t=trim(raw);if(!/^https?:\/\//i.test(t)||t.length>1024)return null;
  try{var u=new URL(t);return u.host&&(mdImage||IMG_EXT.test(u.pathname))?u.href:null;}catch(_e){return null;}
}
var candCache={},candCount=0;
function webImages(text){
  if(!/https?:\/\//i.test(text))return [];
  if(candCache[text])return candCache[text];
  var found=[],taken=[];
  function add(u,at){if(u&&!found.some(function(f){return f.u===u;}))found.push({at:at,u:u});}
  function isTaken(a,b){return taken.some(function(r){return a<r[1]&&r[0]<b;});}
  var re=/(!?)\[[^\]\n]*\]\(\s*(<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\s*\)/g,m;
  while((m=re.exec(text))){taken.push([m.index,re.lastIndex]);var target=m[2];if(target[0]==='<'&&target[target.length-1]==='>')target=target.slice(1,-1);add(webImage(target,m[1]==='!'),m.index);}
  re=/`([^`\n]+)`/g;
  while((m=re.exec(text))){if(isTaken(m.index,re.lastIndex))continue;taken.push([m.index,re.lastIndex]);m[1].split(/\s+/).forEach(function(w){add(webImage(w,false),m.index);});}
  BARE_URL.lastIndex=0;
  while((m=BARE_URL.exec(text))){if(!isTaken(m.index,BARE_URL.lastIndex))add(webImage(m[0],false),m.index);}
  var out=found.sort(function(a,b){return a.at-b.at;}).slice(0,6);
  if(++candCount>2000){candCache={};candCount=0;}
  candCache[text]=out;return out;
}
// Images this page uploaded, by path (each has a folder of its own): known before the server names
// them, also in the tab a draft they were pasted in becomes.
var uploads={},uploadCount=0;
function rememberUpload(path,url){if(++uploadCount>48){uploads={};uploadCount=1;}uploads[path]=url;}
// The images `text` names, in its order: those on the web unless `filesOnly`, and `files`. Null for none.
function imageStrip(text,pane,right,files,filesOnly){
  var all=(filesOnly?[]:webImages(text||'')).concat((files||[]).map(function(f){return {at:text?text.indexOf(f.path):0,f:f};})).sort(function(a,b){return a.at-b.at;});if(!all.length)return null;
  var strip=el('div','dw-istrip'+(right?' right':''));
  all.forEach(function(x){strip.appendChild(x.f?namedImage(pane,x.f):webImageBox(x.u));});
  return strip;
}
function webImageBox(url){
  var a=el('span','dw-img'),img=document.createElement('img'),name=url.split('/').pop().split('?')[0];img.alt='';a.appendChild(img);
  a.addEventListener('click',function(){if(img.src&&img.complete&&img.naturalWidth)viewer(img.src);});
  img.addEventListener('load',function(){var f=fitted(img.naturalWidth,img.naturalHeight,440,200);a.style.width=Math.max(f[0],48)+'px';});
  // A web image that fails says so, as Deck does.
  img.addEventListener('error',function(){a.textContent='';a.className='dw-img bad';a.style.width='';a.style.height='';a.appendChild(ic('photo',11));a.appendChild(el('span',null,F('Cannot show the image: {0}',name)));});
  a.style.width='260px';a.style.height='200px';img.referrerPolicy='no-referrer';img.src=url;
  return a;
}
// An image file: its place is kept from its size (the style's: no larger than the column and the
// layout's bounds, never enlarged), and it loads once it is near the view. A node made again for the
// same file is the same node to isEqualNode: what it shows comes from `fileImages` alone. It is the
// file itself, whatever its size here, so the browser's own menu copies and saves the whole image.
function namedImage(pane,f){
  var a=el('span','dw-img dw-fimg'),img=document.createElement('img'),up=uploads[f.path],id=f.id;img.alt='';a.appendChild(img);
  if(up&&!fileImages[id])fileImages[id]={url:up,bytes:0};
  a.setAttribute('role','button');a.setAttribute('aria-label',baseName(f.path));a._pane=pane;a._id=id;shape(a,f.w,f.h);
  var had=fileImages[id];if(had&&had.url)img.src=had.url;if(had&&had.bad)a.classList.add('gone');
  img.addEventListener('load',function(){if(!(f.w>0))shape(a,img.naturalWidth,img.naturalHeight);});
  img.addEventListener('error',function(){var it=fileImages[id];if(it&&it.url===img.src){it.bad=true;a.classList.add('gone');}});
  a.addEventListener('click',function(){loadImage(pane,id,function(it){if(!it.bad)viewer(it.url);});});
  if(typeof IntersectionObserver==='undefined')loadImage(pane,id);
  else{if(!seenImages)seenImages=new IntersectionObserver(sawImages,{rootMargin:'300px'});seenImages.observe(a);if(nearImages)nearImages.observe(a);}
  return a;
}
// How it is cut: a long page shows its start, a long strip its left end, anything else all of it.
function shape(a,w,h){
  var known=w>0&&h>0;a.classList.toggle('free',!known);if(!known)return;
  a.style.setProperty('--w',w);a.style.setProperty('--h',h);a.style.setProperty('--r',(w/h).toFixed(4));
  a.classList.toggle('tall',w/h<.25);a.classList.toggle('wide',w/h>5);
}
// The files read, by id: {url, bytes, bad, waits}. Three at a time, so that a slow link still has
// room for the conversation; past IMAGES_KEPT the ones used longest ago go, but none near the view.
var fileImages={},imageLine=[],imagesLoading=0,IMAGES_KEPT=96*1024*1024,nearImages=null,seenImages=null;
function sawImages(list){list.forEach(function(e){if(e.isIntersecting)loadImage(e.target._pane,e.target._id);});}
function imageNodes(id){return Array.prototype.filter.call(document.querySelectorAll('.dw-fimg'),function(a){return a._id===id;});}
function showImage(id,it){imageNodes(id).forEach(function(a){if(it.bad)a.classList.add('gone');else if(a.firstChild.src!==it.url)a.firstChild.src=it.url;});}
function loadImage(pane,id,then){
  var it=fileImages[id]||(fileImages[id]={pane:pane,waits:[]});it.used=Date.now();
  if(it.url||it.bad){showImage(id,it);if(then)then(it);return;}
  if(then)it.waits.push(then);
  if(!it.busy){it.busy=true;imageLine.push(id);nextImage();}
}
function nextImage(){
  if(imagesLoading>=3||!imageLine.length)return;
  var id=imageLine.shift(),it=fileImages[id];imagesLoading++;
  P.api('POST',{action:'deckNamedImage',pane:it.pane,id:id}).then(function(j){
    var raw=atob(j.data),bytes=new Uint8Array(raw.length);for(var i=0;i<raw.length;i++)bytes[i]=raw.charCodeAt(i);
    it.url=URL.createObjectURL(new Blob([bytes],{type:j.media_type}));it.bytes=bytes.length;
  }).catch(function(e){
    // The file is no image any more, or gone (a server just started again gives its ids out with the
    // next read of the conversation), and stays a path; a request lost on the way is made again.
    var no=e&&e.message==='image';it.misses=(it.misses||0)+(no?1:0);it.tries=(it.tries||0)+1;
    if(no&&it.misses>=3||e&&e.message==='forbidden')it.bad=true;else if(!no)P.log('deck:file-image',e);
  }).then(function(){
    imagesLoading--;
    if(it.url||it.bad){it.busy=false;showImage(id,it);it.waits.splice(0).forEach(function(f){f(it);});keepImages();}
    else setTimeout(function(){if(imageNodes(id).length){imageLine.push(id);nextImage();}else delete fileImages[id];},Math.min(15000,1500*it.tries));
    nextImage();
  });
}
function keepImages(){
  var ids=Object.keys(fileImages).filter(function(id){return fileImages[id].bytes;}),sum=ids.reduce(function(n,id){return n+fileImages[id].bytes;},0);
  ids.sort(function(a,b){return fileImages[a].used-fileImages[b].used;}).forEach(function(id){
    var nodes=sum>IMAGES_KEPT?imageNodes(id):null,h=window.innerHeight;
    if(!nodes||nodes.some(function(a){var r=a.getBoundingClientRect();return r.bottom>-1500&&r.top<h+1500;}))return;
    sum-=fileImages[id].bytes;URL.revokeObjectURL(fileImages[id].url);delete fileImages[id];nodes.forEach(function(a){a.firstChild.removeAttribute('src');});
  });
}
function copyButton(text,help,cls){
  var b=el('button',cls||'dw-act');b.type='button';b.title=D(help||'Copy');
  function show(done){b.textContent='';b.appendChild(ic(done?'checkmark':'doc.on.doc',10.5));b.appendChild(el('span',null,D(done?'Copied':'Copy')));b.classList.toggle('done',done);}
  show(false);
  b.addEventListener('click',function(e){e.stopPropagation();copy(text);show(true);setTimeout(function(){show(false);},1400);});
  return b;
}
function copy(text){try{if(navigator.clipboard&&window.isSecureContext){navigator.clipboard.writeText(text);return;}}catch(_e){P.log('deck:copy',_e);}if(P.copyText)P.copyText(text);}
function codeBlock(lang,code){
  var card=el('div','dw-codeblock'),head=el('div');head.appendChild(el('span',null,(lang||'code').toLowerCase()));
  head.appendChild(copyButton(code,'Copy',''));card.appendChild(head);
  var pre=el('pre');highlight(code,lang,pre);card.appendChild(pre);return card;
}
function table(head,rows){
  var wrap=el('div','dw-table'),t=el('table'),tr=el('tr');
  head.forEach(function(h){tr.appendChild(el('th',null,h));});t.appendChild(tr);
  rows.forEach(function(r){var row=el('tr');r.forEach(function(c){row.appendChild(inline(c,el('td')));});t.appendChild(row);});
  wrap.appendChild(t);return wrap;
}

// ── Code (DeckCodeTokenizer): keywords, types, strings, numbers, comments; diff lines ──
var KW={
  swift:'import struct class enum protocol extension func var let public private internal fileprivate open static final override if else switch case default for while repeat guard return throw throws try catch async await actor self Self nil true false in where some any init deinit mutating',
  rust:'use mod pub fn struct enum trait impl for let mut const static if else match loop while return async await move self Self super crate where type as in ref true false',
  js:'import export from default function const let var return if else switch case for while async await try catch throw new class extends interface type true false null undefined',
  py:'import from as def class return if elif else for while in not and or is try except finally with async await yield lambda pass break continue True False None self',
  sh:'if then else elif fi for do done case esac in function export local return exit echo cd git cargo swift'
};
var KWSET={};Object.keys(KW).forEach(function(k){KWSET[k]=new Set(KW[k].split(' '));});
KWSET.any=new Set([].concat(KW.swift.split(' '),KW.rust.split(' '),KW.js.split(' ')));
function kwFor(l){
  if(l==='swift')return KWSET.swift;if(l==='rust'||l==='rs')return KWSET.rust;
  if(/^(ts|tsx|typescript|js|jsx|javascript)$/.test(l))return KWSET.js;if(l==='py'||l==='python')return KWSET.py;
  if(/^(sh|zsh|bash|shell)$/.test(l))return KWSET.sh;if(l==='json')return new Set(['true','false','null']);return KWSET.any;
}
function span(into,text,cls){if(!text)return;if(!cls){into.appendChild(document.createTextNode(text));return;}into.appendChild(el('span',cls,text));}
function highlightLine(line,lang,into){
  var l=(lang||'').toLowerCase();
  if(l==='diff'||l==='patch'){
    if(line[0]==='+'&&line.indexOf('+++')!==0)return span(into,line,'a');
    if(line[0]==='-'&&line.indexOf('---')!==0)return span(into,line,'r');
    if(line.indexOf('@@')===0||line.indexOf('diff ')===0)return span(into,line,'u');
  }
  var kws=kwFor(l),hash=/^(python|py|bash|sh|zsh|shell|yaml|yml|toml|ruby)$/.test(l),slash=!hash&&l!=='json';
  var cs=Array.from(line),n=cs.length,i=0,plain='';
  function flush(){span(into,plain);plain='';}
  var letter=/[\p{L}_]/u,word=/[\p{L}\p{N}_]/u,digit=/\p{N}/u;
  while(i<n){
    var c=cs[i];
    if((slash&&c==='/'&&cs[i+1]==='/')||(hash&&c==='#')){flush();span(into,cs.slice(i).join(''),'c');return;}
    if(c==='"'||c==="'"){flush();var j=i+1,esc=false;while(j<n){var d=cs[j];if(esc)esc=false;else if(d==='\\')esc=true;else if(d===c){j++;break;}j++;}span(into,cs.slice(i,j).join(''),'s');i=j;continue;}
    if(c==='@'&&i+1<n&&letter.test(cs[i+1])){flush();var k=i+1;while(k<n&&word.test(cs[k]))k++;span(into,cs.slice(i,k).join(''),'y');i=k;continue;}
    if(digit.test(c)&&(i===0||!/\p{L}/u.test(cs[i-1]))){flush();var q=i+1;while(q<n&&/[\p{N}._xa-fA-F]/u.test(cs[q]))q++;span(into,cs.slice(i,q).join(''),'n');i=q;continue;}
    if(letter.test(c)){var e=i+1;while(e<n&&word.test(cs[e]))e++;var w=cs.slice(i,e).join('');
      if(kws.has(w)){flush();span(into,w,'k');}else if(w.length>=2&&/\p{Lu}/u.test(w[0])){flush();span(into,w,'y');}else plain+=w;i=e;continue;}
    plain+=c;i++;
  }
  flush();
}
function highlight(code,lang,into){
  var lines=String(code).split('\n');
  if(code.length>60000){into.textContent=code;return into;}
  lines.forEach(function(line,k){highlightLine(line,lang,into);if(k+1<lines.length)into.appendChild(document.createTextNode('\n'));});
  return into;
}

// ── A tool's output: its colours kept (DeckANSIParser) ──
var ANSI16={dark:['#262931','#F05A5A','#4ACC7D','#F0BD40','#63A3FA','#C282FA','#38C7D9','#D9DEE6','#737A8A','#FA7A7A','#6EE69E','#FAD66B','#8CC2FF','#DBA6FF','#66E3F0','#FAFAFC'],
  light:['#1F2129','#CC2B2B','#179442','#AD7305','#2463D9','#8C38D1','#0A859E','#666E7D','#757D8C','#E04040','#1FAD52','#C78709','#3378F0','#A64DE6','#0F9EB8','#121417']};
function ansiColor(c,dark){
  if(c==null)return null;if(typeof c==='string')return c;
  if(c<16)return ANSI16[dark?'dark':'light'][c];
  if(c<232){var n=c-16,m=[0,95,135,175,215,255];return 'rgb('+m[Math.floor(n/36)]+','+m[Math.floor(n%36/6)]+','+m[n%6]+')';}
  var g=8+(c-232)*10;return 'rgb('+g+','+g+','+g+')';
}
function ansi(raw,into,max){
  var text=String(raw||'');if(text.length>(max||10000))text=text.slice(-(max||10000));
  text=text.replace(/\r\n/g,'\n').replace(/\r/g,'').replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[P^_X][\s\S]*?(?:\x1b\\|\x07)|\x1b[()#%+\-./*][0-9A-Za-z]|\x1b[@-Z\\\-_78=>]/g,'');
  if(text.indexOf('\x1b')<0){into.textContent=text.replace(/[\x00-\x08\x0b-\x1f]/g,'');return into;}
  var dark=document.documentElement.getAttribute('data-appearance')==='dark',st={},buf='',re=/\x1b\[([0-9;:]*)([@-~])/g,m,at=0;
  function flush(){if(!buf)return;var s=el('span');var fg=ansiColor(st.inv?st.bg:st.fg,dark),bg=ansiColor(st.inv?st.fg:st.bg,dark);
    if(fg)s.style.color=fg;if(bg)s.style.background=bg;if(st.dim)s.style.opacity='.6';
    s.className=(st.b?'dw-ansi-b ':'')+(st.i?'dw-ansi-i ':'')+(st.u?'dw-ansi-u':'');s.textContent=buf;into.appendChild(s);buf='';}
  function sgr(p){
    if(!p){st={};return;}var codes=p.split(p.indexOf(';')>=0?';':':').map(function(x){return parseInt(x,10)||0;});
    for(var i=0;i<codes.length;i++){var c=codes[i];
      if(c===0)st={};else if(c===1)st.b=true;else if(c===2)st.dim=true;else if(c===3)st.i=true;else if(c===4)st.u=true;else if(c===7)st.inv=true;
      else if(c===22){st.b=false;st.dim=false;}else if(c===23)st.i=false;else if(c===24)st.u=false;else if(c===27)st.inv=false;
      else if(c>=30&&c<=37)st.fg=c-30;else if(c===39)st.fg=null;else if(c>=40&&c<=47)st.bg=c-40;else if(c===49)st.bg=null;
      else if(c>=90&&c<=97)st.fg=c-82;else if(c>=100&&c<=107)st.bg=c-92;
      else if(c===38||c===48){var key=c===38?'fg':'bg';if(codes[i+1]===5){st[key]=codes[i+2];i+=2;}else if(codes[i+1]===2){st[key]='rgb('+codes[i+2]+','+codes[i+3]+','+codes[i+4]+')';i+=4;}}
    }
  }
  while((m=re.exec(text))){buf+=text.slice(at,m.index);if(m[2]==='m'){flush();sgr(m[1]);}at=re.lastIndex;}
  buf+=text.slice(at);flush();return into;
}

// ── Steps (DeckTurnSegment, DeckInlineToolClusterView, DeckThoughtRowView, DeckInlineToolRowView) ──
var TOOL_NAMES={run_command:'Bash',read_file:'Read',view_file:'Read',write_file:'Create',write_to_file:'Create',edit_file:'Edit',replace_file_content:'Edit',multi_replace_file_content:'Edit',MultiEdit:'Edit',grep_search:'Search',find_by_name:'Search',TodoWrite:'Todo',Task:'Agent'};
var FILE_TOOLS=/^(Read|Edit|MultiEdit|Write|NotebookEdit|read_file|view_file|write_file|write_to_file|edit_file|replace_file_content|multi_replace_file_content)$/;
function toolName(n){if(TOOL_NAMES[n])return TOOL_NAMES[n];if(/^mcp__/.test(n)){var p=n.slice(5).split('__');return p.length>1?p[0]+' · '+p.slice(1).join('__'):n.slice(5);}return n;}
function detailIsPath(t){return FILE_TOOLS.test(t.name||'')&&!!t.detail&&String(t.detail).indexOf('\n')<0;}
function toolGlyph(n){
  var low=n.toLowerCase();
  if(/^mcp_/.test(n))return'puzzlepiece.extension';
  var fixed={TaskStop:'stop.circle',KillShell:'stop.circle',REPL:'chevron.left.forwardslash.chevron.right',Poll:'clock',Monitor:'clock',ScheduleWakeup:'clock',swarm_wait:'clock',Skill:'book',
    SendMessage:'paperplane',send_message:'paperplane',post_message:'paperplane',AskUserQuestion:'questionmark.bubble',ask_question:'questionmark.bubble',question:'questionmark.bubble',
    Goal:'target',CreateGoal:'target',UpdateGoal:'target',Agent:'sparkles',Task:'sparkles',invoke_subagent:'sparkles',manage_subagents:'sparkles',swarm:'sparkles',spawnAgent:'sparkles',collabAgentToolCall:'sparkles',
    ImageView:'photo',imageView:'photo',view_image:'photo'};
  if(fixed[n])return fixed[n];
  if(low==='todowrite'||low.indexOf('plan')>=0)return'checklist';
  if(/bash|ran|command|shell/.test(low))return'terminal';
  if(low==='write'||/create|write_/.test(low))return'doc.badge.plus';
  if(/edit|write|patch|created/.test(low))return'pencil.line';
  if(/web|fetch/.test(low))return'globe';
  if(low==='read'||/read_file|view_file/.test(low))return'doc.text';
  if(/read|explore|search|grep|glob/.test(low))return'magnifyingglass';
  if(/agent|task|subagent/.test(low))return'sparkles';
  return'wrench.and.screwdriver';
}
function resolved(turn){
  if(turn.steps&&turn.steps.length)return turn.steps;
  var out=[];
  if(trim(turn.thinking))out.push({id:turn.id+'-synth-think',kind:'thinking',text:turn.thinking});
  (turn.tools||[]).forEach(function(t,k){out.push({id:turn.id+'-synth-tool-'+k,kind:'tool',tool:t});});
  if(trim(turn.text))out.push({id:turn.id+'-synth-text',kind:'text',text:turn.text,named:turn.named});
  return out;
}
function segments(turn){
  var out=[],batch=[];
  function flush(){if(batch.length){out.push({kind:'work',id:'tools-'+batch[0].id,items:batch});batch=[];}}
  resolved(turn).forEach(function(s){
    var text=trim(s.text);
    if(s.kind==='thinking'){if(text)batch.push({id:s.id,thought:text});}
    else if(s.kind==='tool'){if(s.tool)batch.push({id:s.id,turn:turn.id,tool:s.tool});}
    else{flush();if(text)out.push({kind:s.kind==='commentary'?'remark':'text',id:s.id,text:text,named:s.named});}
  });
  flush();return out;
}
function preview(text){
  var out=text.split('\n').filter(function(l){return !/^[ \t]*```/.test(l);}).map(function(l){l=l.replace(/^[ \t]+/,'').replace(/^[#>]+/,'');return l.replace(/^[-*+] /,'');}).join(' ');
  return out.replace(/\*\*|__|`/g,'').split(/\s+/).filter(Boolean).join(' ').slice(0,600);
}
function isLong(text){return text.length>600||(text.match(/\n/g)||[]).length>=8;}
function dur(ms){return ms>=60000?Math.floor(ms/60000)+'m'+Math.floor(ms/1000)%60+'s':ms>=1000?(ms/1000).toFixed(1)+'s':ms+'ms';}
function baseName(p){var i=p.lastIndexOf('/');return i>=0?p.slice(i+1):p;}
function dirOf(p){var i=p.lastIndexOf('/');var d=i>=0?p.slice(0,i):'';return d==='.'?'':d;}

// A row's state: open or not, against how it starts (an edit open, the rest closed); the
// middle of a long work log shown or folded. Kept per pane through redraws.
var toggled={},shownAll={},diffAll={},cmdAll={},subs={};
function thoughtRow(ctx,item,live){
  var key=ctx.pane+'|'+item.id,open=!!toggled[key],wrap=el('div','dw-step');wrap._it=item;wrap._live=!!live;
  var head=el('button','dw-sh'+(live?' live':''));head.type='button';head.appendChild(ic('brain',10.5));
  head.appendChild(open?el('span','nm',D(live?'Thinking':'Thought')):el('span','pv',preview(item.thought)));
  head.appendChild(el('span','sp'));var cv=ic(open?'chevron.down':'chevron.right',9);cv.classList.add('cv');head.appendChild(cv);
  head.addEventListener('click',function(){steady(wrap,!open,function(){toggled[key]=!toggled[key];var fresh=thoughtRow(ctx,item,live);wrap.replaceWith(fresh);return fresh;});});
  wrap.appendChild(head);
  if(open){var body=el('div','dw-tb');body.appendChild(markdown(item.thought));
    if(isLong(item.thought)){var end=el('button','end',D('Collapse'));end.type='button';end.addEventListener('click',function(){steady(end,false,function(){toggled[key]=false;var fresh=thoughtRow(ctx,item,live);wrap.replaceWith(fresh);return fresh;});});body.appendChild(end);}
    wrap.appendChild(body);}
  return wrap;
}
// Collapsing from below what folds: the row comes back on screen if it went above it.
function keepInView(node){var sc=node.closest('.dw-scroll');if(!sc)return;var top=node.getBoundingClientRect().top-sc.getBoundingClientRect().top;if(top<0)sc.scrollTop+=top-8;}
// `fn(event)` as soon as a finger or a button rests on `node`, ahead of its click; not for a finger that scrolls.
function early(node,fn){var t=0;node.addEventListener('pointerdown',function(e){clearTimeout(t);t=setTimeout(function(){fn(e);},45);});node.addEventListener('pointercancel',function(){clearTimeout(t);});}
// ── A tool read whole ──
// A conversation comes without what a row shows only once it is opened (`slim`, web_terminal_deck.rs):
// such a tool carries a mark, `cut`, and what is missing is read when it is to show (deckTool). Kept
// by row: `tool`, whole, as it was at the mark `cut`. A tool that went on has another mark and is
// read again, the older one showing meanwhile. Nothing can be read (no ctx.s) of the conversation an
// earlier agent held in the tab.
var wholes={},WHOLE_MS=15000;
function wholeOf(ctx,item){return wholes[ctx.pane+'|'+item.id]||{};}
function readWhole(ctx,item,again){
  var mark=item.tool.cut,key=ctx.pane+'|'+item.id,w=wholes[key]||(wholes[key]={}),timer=0;
  if(!mark||!ctx.s||w.cut===mark||w.asked===mark&&!(again&&w.err))return;
  w.asked=mark;w.err=false;
  // Where the turn after it starts: an earlier page of the log that ends there has the tool.
  var turns=ctx.s.t?ctx.s.t.turns:[],at=turns.findIndex(function(x){return x.id===item.turn;}),next=at<0?null:turns.slice(at+1).filter(function(x){return x.at!=null;})[0];
  function end(e,j){
    if(!timer)return;clearTimeout(timer);timer=0;
    if(j&&j.tool){w.tool=j.tool;w.cut=j.cut||mark;}else if(w.asked===mark){w.err=true;P.log('deck:tool',e);}
    if(w.row)redrawRow(w.row);
  }
  timer=setTimeout(function(){end(new Error('timeout'));},WHOLE_MS);
  P.api('POST',{action:'deckTool',pane:ctx.pane,turn:item.turn,step:item.id,cut:mark,before:next?next.at:undefined}).then(function(j){end(null,j);},end);
}
// The tool as it is now, with what was left out of it from the whole one.
function filled(t,whole){
  var out=Object.assign({},t);
  if(t.cutOutput)out.output=whole.output;
  if(t.cutDetail)out.detail=whole.detail;
  if((t.fileChanges||[]).some(function(c){return c.cutLines;})&&whole.fileChanges)out.fileChanges=whole.fileChanges;
  return out;
}
// A row whose missing part came, drawn again once the view rests: the rows above it stay where they are.
function redrawRow(row){
  held.settled(function(){
    if(!row.isConnected)return;
    if(!holdEnd)mark();
    row.replaceWith(toolRow(row._ctx,row._it,row._live));
    if(!holdEnd)hold();
  });
}
// A step as it is drawn: the same one read again has the same content (a patched read keeps its object).
function sameItem(a,b){return a.id===b.id&&a.thought===b.thought&&(a.tool===b.tool||!!a.tool&&!!b.tool&&JSON.stringify(a.tool)===JSON.stringify(b.tool));}
function toolRow(ctx,item,live){
  var thin=item.tool,key=ctx.pane+'|'+item.id,w=thin.cut?wholeOf(ctx,item):{},t=w.tool?filled(thin,w.tool):thin,changes=t.fileChanges||[],todos=t.todos||[];
  var showsOutput=!changes.length||t.isError===true,output=showsOutput&&trim(t.output)?t.output:null;
  var isPath=detailIsPath(t),detail=String(t.detail||''),commandIsLong=!isPath&&(detail.length>72||detail.indexOf('\n')>=0);
  // A long command shows its first lines until the rest is asked for (`cmdAll`); `cutCmd`: what is here is its start.
  var cutCmd=commandIsLong&&!w.tool&&thin.cutDetail||null,fold=commandIsLong?cmdFold(detail,cutCmd):null,allCmd=!fold||!!cmdAll[key];
  // Opened, it shows something that was left out of it.
  var lacks=!!ctx.s&&(showsOutput&&!!thin.cutOutput||commandIsLong&&!!thin.cutDetail&&allCmd);
  var sub=t.subagentLog||null,expandable=changes.length||todos.length||commandIsLong||output!=null||lacks||sub;
  var open=!!expandable&&(!!toggled[key]!==(changes.length>0));
  var wrap=el('div','dw-step'),head=el('div','dw-sh'+(live?' live':'')+(t.isError===true?' err':''));head.setAttribute('role','button');wrap._it=item;wrap._live=!!live;wrap._ctx=ctx;
  if(t.hint)head.title=t.hint;
  head.appendChild(ic(toolGlyph(t.name||''),10.5));head.appendChild(el('span','nm',toolName(t.name||'')));
  // The subject: a file as its name with the folder dimmed, several files as a count, else the command or query.
  var path=changes.length===1?changes[0].path:(isPath?detail:null),subject=null;
  if(changes.length>1){subject=el('span','sj');subject.appendChild(el('span','fs',F('{0} files',changes.length)));}
  else if(path){subject=el('span','sj');subject.appendChild(el('span','f',baseName(path)));var dd=dirOf(path);if(dd)subject.appendChild(el('span','dir',dd));}
  else if(detail){subject=el('span','sj');subject.appendChild(el('span','cm',detail.replace(/\n/g,' ')));}
  var web=!path&&changes.length<2?webURL(detail):null;
  if(subject&&(path||web)){var a=link(subject,web,web?null:path);a.className='sj';a.addEventListener('click',function(e){e.stopPropagation();});subject=a;}
  if(subject)head.appendChild(subject);
  if(t.resultSummary)head.appendChild(el('span','rs',t.resultSummary));
  var adds=0,dels=0;changes.forEach(function(c){adds+=c.additions||0;dels+=c.deletions||0;});
  if(changes.length&&(adds||dels)){var ad=el('span','ad');if(adds)ad.appendChild(el('span','a','+'+adds));if(dels)ad.appendChild(el('span','r','−'+dels));head.appendChild(ad);}
  head.appendChild(el('span','sp'));
  if(t.durationMs>0)head.appendChild(el('span','du',dur(t.durationMs)));
  if(t.exitCode!=null)head.appendChild(el('span','dw-badge '+(t.exitCode===0?'ok':'bad'),'exit '+t.exitCode));
  else if(t.isError===true)head.appendChild(el('span','dw-badge bad',D('Failed')));
  if(expandable){var cv=ic(open?'chevron.down':'chevron.right',9);cv.classList.add('cv');head.appendChild(cv);
    if(lacks&&!open)early(head,function(e){if(!e.target.closest('a'))readWhole(ctx,item,true);});
    head.addEventListener('click',function(){steady(wrap,!open,function(){toggled[key]=!toggled[key];if(lacks&&!open)readWhole(ctx,item,true);var fresh=toolRow(ctx,item,live);wrap.replaceWith(fresh);return fresh;});});}
  wrap.appendChild(head);
  if(open){
    var body=el('div','dw-sb'),wait=lacks&&!w.tool;
    if(lacks||changes.some(function(c,k){return diffAll[key+'|'+k];}))readWhole(ctx,item);
    w=wholeOf(ctx,item);w.row=wrap;
    if(todos.length)body.appendChild(todoList(todos));
    changes.forEach(function(c,k){body.appendChild(diffView(ctx,key+'|'+k,c,changes.length>1,item));});
    if(sub)body.appendChild(subagent(ctx,sub,detail,/后台运行中/.test(t.resultSummary||'')));
    var shown=fold&&(cutCmd||!allCmd)?fold[0]:detail,foot=fold&&!(cutCmd&&(allCmd||!ctx.s))?cmdFoot(ctx,item,key,fold[1]):null;
    if(toolName(t.name||'')==='Bash'&&(commandIsLong||output!=null||wait)){
      var card=el('div','dw-shell'+(t.isError===true?' err':'')),cmd=el('div');cmd.appendChild(el('b',null,'$'));cmd.appendChild(el('span',null,shown));card.appendChild(cmd);if(foot)card.appendChild(foot);
      if(output!=null)card.appendChild(ansi(output,el('pre')));body.appendChild(card);
    }else{
      if(commandIsLong){body.appendChild(el('pre','dw-detail',shown));if(foot)body.appendChild(foot);}
      if(output!=null)body.appendChild(ansi(output,el('pre','dw-out'+(t.isError===true?' err':''))));
    }
    if(wait){
      var line=el(w.err?'button':'div','dw-wait',D(w.err?'Could not read it; tap to try again':'Reading…'));body.appendChild(line);
      if(w.err)line.addEventListener('click',function(){readWhole(ctx,item,true);redrawRow(wrap);});
    }
    wrap.appendChild(body);
  }
  return wrap;
}
// What a long command shows before the rest of it is asked for, and how many lines that is; null for
// one that shows whole (the rule of Fugue Agents, `DeckCommandFold`). `cut`: the lines and characters
// of the whole command, when `text` is its start.
function cmdFold(text,cut){
  var l=text.split('\n'),lines=cut?cut[0]:l.length;if(lines<=8&&(cut?cut[1]:text.length)<=700)return null;
  var s=l.slice(0,6).join('\n');if(s.length>400||cut&&s===text)s=s.slice(0,400).replace(/[\ud800-\udbff]$/,'')+'…';
  return [s,lines-s.split('\n').length];
}
function cmdFoot(ctx,item,key,hidden){
  var all=!!cmdAll[key],b=el('button','dw-dfoot dw-cfoot');b.type='button';b.appendChild(ic(all?'chevron.up':'chevron.down',8.5));
  b.appendChild(el('span',null,all?D('Collapse'):hidden?F('Show the other {0} lines',hidden):D('Show all of it')));
  // Opening, the row stays where it is; closing, the button does. What the conversation came without is read first.
  if(!all&&item.tool.cutDetail)early(b,function(){readWhole(ctx,item,true);});
  b.addEventListener('click',function(){if(!all&&item.tool.cutDetail)readWhole(ctx,item,true);var row=b.closest('.dw-step');steady(all?b:row,!all,function(){
    cmdAll[key]=!all;var fresh=toolRow(row._ctx,row._it,row._live);row.replaceWith(fresh);return all?fresh.querySelector('.dw-cfoot'):fresh;});});
  return b;
}
function todoList(todos){
  var box=el('div','dw-todos');
  todos.forEach(function(td){var r=el('div',td.status);r.appendChild(ic(td.status==='completed'?'checkmark.circle.fill':td.status==='in_progress'?'circle.inset.filled':'circle',10.5));r.appendChild(el('span',null,td.text));box.appendChild(r);});
  return box;
}
// An edit as `git diff` prints it, both line numbers in the gutter; 14 lines, then the rest on demand.
function diffLines(c){
  var out=[];
  (c.hunks||[]).forEach(function(h,k){
    if(k>0)out.push({sep:(h.oldStart!=null||h.newStart!=null)?'@@ -'+(h.oldStart||0)+' +'+(h.newStart||0)+' @@':'⋯'});
    var o=h.oldStart,n=h.newStart;
    (h.lines||[]).forEach(function(raw){var text=raw.slice(1).replace(/\t/g,'    ');
      if(raw[0]==='+'){out.push({kind:'add',n:n,text:text});if(n!=null)n++;}
      else if(raw[0]==='-'){out.push({kind:'del',o:o,text:text});if(o!=null)o++;}
      else{out.push({kind:'ctx',o:o,n:n,text:text});if(o!=null)o++;if(n!=null)n++;}});
  });
  return out;
}
function diffView(ctx,key,c,showsPath,item){
  var all=diffLines(c),cut=c.cutLines||0,showAll=!!diffAll[key]&&!cut,visible=showAll?all:all.slice(0,14),hidden=all.length-visible.length+cut+(c.omittedLines||0);
  var numbered=(c.hunks||[]).some(function(h){return h.oldStart!=null||h.newStart!=null;});
  var widest=0;all.forEach(function(l){widest=Math.max(widest,l.o||0,l.n||0);});var gw=Math.max(2,String(widest).length)*6.4+2;
  var box=el('div','dw-diff');
  if(showsPath){var hd=el('div','hd');hd.appendChild(el('span',null,c.path));var ad=el('span','ad');if(c.additions)ad.appendChild(el('span','a','+'+c.additions));if(c.deletions)ad.appendChild(el('span','r','−'+c.deletions));hd.appendChild(ad);box.appendChild(hd);}
  visible.forEach(function(l){
    if(l.sep){box.appendChild(el('div','dw-dsep',l.sep));return;}
    var r=el('div','dw-dl '+l.kind+(numbered?'':' plain'));
    if(numbered){var g=el('span','g'),a=el('span',null,l.o!=null&&l.kind!=='add'?String(l.o):'\u00a0'),b=el('span',null,l.n!=null&&l.kind!=='del'?String(l.n):'\u00a0');a.style.width=gw+'px';b.style.width=(gw+4)+'px';g.appendChild(a);g.appendChild(b);r.appendChild(g);}
    r.appendChild(el('span','m',l.kind==='add'?'+':l.kind==='del'?'-':' '));r.appendChild(el('span','x',l.text||' '));box.appendChild(r);
  });
  function redraw(){var fresh=diffView(ctx,key,c,showsPath,item);box.replaceWith(fresh);return fresh;}
  if(!showAll&&(all.length>visible.length||cut&&ctx.s)){
    // The lines the conversation came without are read first; the row is drawn again with them.
    var more=el('button','dw-dfoot'),asked=cut&&diffAll[key],err=asked&&wholeOf(ctx,item).err;more.type='button';more.appendChild(ic('chevron.down',8.5));
    more.appendChild(el('span',null,err?D('Could not read it; tap to try again'):asked?D('Reading…'):F('Show the other {0} lines',hidden)));
    if(cut)early(more,function(){readWhole(ctx,item,true);});
    more.addEventListener('click',function(){
      diffAll[key]=true;if(!cut){steady(box,true,redraw);return;}
      readWhole(ctx,item,true);var row=box.closest('.dw-step');steady(row,true,function(){var fresh=toolRow(row._ctx,row._it,row._live);row.replaceWith(fresh);return fresh;});
    });box.appendChild(more);}
  else if(showAll&&all.length>14){var less=el('button','dw-dfoot');less.type='button';less.appendChild(ic('chevron.up',8.5));less.appendChild(el('span',null,c.omittedLines>0?F('Collapse ({0} more lines not shown)',c.omittedLines):D('Collapse')));less.addEventListener('click',function(){steady(less,false,function(){diffAll[key]=false;return redraw().lastChild;});});box.appendChild(less);}
  else if(hidden>0)box.appendChild(el('div','dw-dfoot',F('{0} more lines not shown',hidden)));
  return box;
}
// What a subagent did, read from its own log when the row opens, and every 2 s while it runs.
function subagent(ctx,path,title,running){
  var key=ctx.pane+'|'+path,st=subs[key]||(subs[key]={steps:null,at:0}),box=el('div','dw-sub');
  function draw(){
    box.textContent='';var steps=st.steps||[],tools=steps.filter(function(s){return s.kind==='tool';}).length,hidden=Math.max(0,steps.length-60);
    var hd=el('div','hd');hd.appendChild(el('span',null,st.steps?D('Subagent steps')+' · '+F('{0} tool calls',tools)+(hidden?' · '+F('first {0} steps not shown',hidden):'')+(running?' · '+D('running'):''):D('Subagent steps')+' · '+D('Reading…')));
    // Its whole conversation, read-only, over the window.
    var all=el('a');all.appendChild(el('span',null,D('View the whole run')));all.appendChild(ic('arrow.up.right',8));all.addEventListener('click',function(e){e.stopPropagation();openSubagent(ctx,path,title);});hd.appendChild(all);
    box.appendChild(hd);
    steps.slice(-60).forEach(function(s){
      if(s.kind==='tool'&&s.tool)box.appendChild(toolRow({pane:ctx.pane},{id:'sub:'+path+':'+s.id,tool:s.tool},false));
      else if(trim(s.text))box.appendChild(el('div','tx '+s.kind,trim(s.text)));
    });
  }
  function load(){
    if(st.loading)return;st.loading=true;
    P.api('POST',{action:'deckTranscript',pane:ctx.pane,subagent:path}).then(function(j){st.steps=j.steps||[];st.at=Date.now();})
      .catch(function(e){P.log('deck:subagent',e);st.steps=st.steps||[];}).then(function(){st.loading=false;if(box.isConnected)draw();
        if(running&&box.isConnected)setTimeout(function(){if(box.isConnected)load();},2000);});
  }
  draw();if(!st.steps||running||Date.now()-st.at>2000)load();
  return box;
}
function workCluster(ctx,seg,live){var box=el('div','dw-work');fillWork(box,ctx,seg,live);return box;}
// A run of steps drawn, or drawn again: a row whose step did not change stays the node it is.
function fillWork(box,ctx,seg,live){
  var items=seg.items,key=ctx.pane+'|'+seg.id,hidden=items.length-5,foldable=hidden>=3?hidden:0,all=!!shownAll[key],old={},want=[],fold=null;
  for(var n=box.firstElementChild;n;n=n.nextElementSibling){if(n._it)old[n._it.id]=n;else if(n._all===all)fold=n;}
  box.classList.toggle('live',!!live);
  function row(k){
    var it=items[k],isLive=!!live&&k===items.length-1,had=old[it.id];
    if(had&&had._live===isLive&&sameItem(had._it,it)){had._it=it;want.push(had);}else want.push(it.tool?toolRow(ctx,it,isLive):thoughtRow(ctx,it,isLive));
  }
  // The middle's fold, said by its button: between the rows shown, or after the middle once it shows.
  function button(){
    var b=fold,text=F(all?'Collapse {0} steps':'Show {0} more steps',foldable);
    if(!b){b=el('button','dw-fold');b.type='button';b._all=all;b.appendChild(ic(all?'chevron.up.circle':'ellipsis.circle',10.5));b.appendChild(el('span'));
      b.addEventListener('click',function(){
        // Opened, the rows before it stay and the middle unfolds under them; closed, the button's place does.
        if(!all)steady(b.previousSibling,true,function(){shownAll[key]=true;fillWork(box,ctx,box._seg||seg,box._live);});
        else{steady(b,false,function(){shownAll[key]=false;fillWork(box,ctx,box._seg||seg,box._live);return box.querySelector(':scope>.dw-fold');});keepInView(box);}
      });}
    if(b.lastChild.textContent!==text)b.lastChild.textContent=text;want.push(b);
  }
  if(foldable&&!all){row(0);row(1);row(2);button();row(items.length-2);row(items.length-1);}
  else items.forEach(function(_it,k){row(k);if(foldable&&k===items.length-3)button();});
  box._seg=seg;box._live=!!live;place(box,want);
}

// ── Images a prompt carried (DeckTurnImageGrid): fetched by hash, then kept ──
var imageURLs={},imageWaits={};
function imageURL(pane,hash,done){
  if(imageURLs[hash])return done(imageURLs[hash]);
  (imageWaits[hash]=imageWaits[hash]||[]).push(done);if(imageWaits[hash].length>1)return;
  P.api('POST',{action:'deckImage',pane:pane,hash:hash}).then(function(j){imageURLs[hash]='data:'+(j.media_type||'image/png')+';base64,'+j.data;})
    .catch(function(e){P.log('deck:image',e);}).then(function(){var w=imageWaits[hash]||[];delete imageWaits[hash];w.forEach(function(f){f(imageURLs[hash]||null);});});
}
function fitted(w,h,mw,mh){if(!(w>0&&h>0))return [mw,mh];var s=Math.min(1,mw/w,mh/h);return [Math.round(w*s),Math.round(h*s)];}
function imageGrid(pane,images,numbered){
  var box=el('div','dw-imgs'),single=images.length===1;
  for(var at=0;at<images.length;at+=3){
    var line=el('div');
    images.slice(at,at+3).forEach(function(im,k){
      var size=single?fitted(im.width,im.height,320,240):fitted(im.width,im.height,132,112),a=el('span','dw-img');
      a.style.width=size[0]+'px';a.style.height=size[1]+'px';if(numbered)a.appendChild(el('b',null,String(at+k+1)));
      var img=document.createElement('img');img.alt='';a.insertBefore(img,a.firstChild);
      imageURL(pane,im.hash,function(u){if(u)img.src=u;});
      a.addEventListener('click',function(){if(img.src)viewer(img.src);});
      line.appendChild(a);
    });
    box.appendChild(line);
  }
  return box;
}
// An image over the page: the file itself, so the browser's own menu copies and saves all of it. A click, Esc,
// its button or the phone's back closes it. Larger than the window (its actual size, by the button as in Deck;
// a pinch; Ctrl and the wheel) it is dragged, no further than its edges, or moved with the wheel.
var closeViewer=null;
function viewer(src){
  if(closeViewer)closeViewer();
  var touch='ontouchstart' in window,v=el('div'),i=document.createElement('img'),z=1,tx=0,ty=0,g=null,d=null,moved=false,tapT=0;
  v.id='dw-viewer';i.src=src;v.appendChild(i);
  function button(run){var b=el('button');b.type='button';b.addEventListener('click',function(e){e.stopPropagation();run();});v.appendChild(b);return b;}
  function face(b,icon,label){b.textContent='';b.appendChild(ic(icon,14));b.title=D(label);b.setAttribute('aria-label',D(label));}
  face(button(close),'xmark','Close');
  var size=touch?null:button(function(){zoom(z>1?1:actual());});if(size)size.hidden=true;
  // Its size fitted to the window, not rounded: enlarged, half a pixel is several. Its actual size is `actual` times that.
  function fit(){var c=getComputedStyle(i);return [parseFloat(c.width)||0,parseFloat(c.height)||0];}
  function actual(){var w=fit()[0];return w?Math.max(1,i.naturalWidth/w):1;}
  function apply(){
    var f=fit(),x=Math.max(0,(f[0]*z-v.clientWidth)/2),y=Math.max(0,(f[1]*z-v.clientHeight)/2);
    tx=Math.max(-x,Math.min(x,tx));ty=Math.max(-y,Math.min(y,ty));
    i.style.transform=z===1?'':'translate3d('+tx+'px,'+ty+'px,0) scale('+z+')';i.style.borderRadius=6/z+'px';v.classList.toggle('over',x>0||y>0);
    if(size){size.hidden=z===1&&actual()<1.01;if(size._z!==z>1){size._z=z>1;face(size,z>1?'arrow.down.right.and.arrow.up.left':'arrow.up.left.and.arrow.down.right',z>1?'Fit to window':'Actual size');}}
  }
  // `to` times the fitted size, what is at (x, y) staying there: the middle of the window when not said.
  function zoom(to,x,y){
    var cx=x==null?0:x-v.clientWidth/2,cy=y==null?0:y-v.clientHeight/2;to=Math.max(1,Math.min(Math.max(6,actual()),to));
    tx=cx-(cx-tx)*to/z;ty=cy-(cy-ty)*to/z;z=to;apply();
  }
  // A long page fitted to the window's height is a line: with a mouse it starts as wide as it is, at its top.
  i.addEventListener('load',function(){if(!touch&&i.naturalWidth/i.naturalHeight<.25){zoom(Math.min(i.naturalWidth,v.clientWidth*.94)/fit()[0]);ty=fit()[1]*z;}apply();});
  function close(){v.remove();document.removeEventListener('keydown',key,true);window.removeEventListener('resize',apply);['mousemove','mouseup'].forEach(function(k){document.removeEventListener(k,drag,true);});if(closeViewer===close)closeViewer=null;}
  closeViewer=close;
  function key(e){if(e.key==='Escape'){e.preventDefault();e.stopPropagation();close();}}
  // The left button; a Mac's Ctrl-click is the right one, for the browser's menu.
  v.addEventListener('mousedown',function(e){moved=false;if(e.button||e.ctrlKey||!v.classList.contains('over')||e.target.closest('button'))return;e.preventDefault();d={x:e.clientX,y:e.clientY,tx:tx,ty:ty};v.classList.add('drag');});
  function drag(e){
    if(!d)return;
    if(e.type==='mouseup'||!(e.buttons&1)){d=null;v.classList.remove('drag');return;}
    if(Math.hypot(e.clientX-d.x,e.clientY-d.y)>3)moved=true;
    if(moved){tx=d.tx+e.clientX-d.x;ty=d.ty+e.clientY-d.y;apply();}
  }
  ['mousemove','mouseup'].forEach(function(k){document.addEventListener(k,drag,true);});
  v.addEventListener('wheel',function(e){
    var k=e.deltaMode===1?16:1;if(!e.ctrlKey&&!v.classList.contains('over'))return;e.preventDefault();
    if(e.ctrlKey)zoom(z*Math.exp(-Math.max(-50,Math.min(50,e.deltaY*k))*.01),e.clientX,e.clientY);else{tx-=e.deltaX*k;ty-=e.deltaY*k;apply();}
  },{passive:false});
  // Touch: pinch to zoom, one finger drags when zoomed, a double tap zooms in or back; a single tap closes.
  function pts(e){var a=e.touches[0],b=e.touches[1];return b?{d:Math.hypot(a.clientX-b.clientX,a.clientY-b.clientY),x:(a.clientX+b.clientX)/2,y:(a.clientY+b.clientY)/2}:{d:0,x:a.clientX,y:a.clientY};}
  function grip(e){g={q:pts(e),z:z,tx:tx,ty:ty};}
  v.addEventListener('touchstart',function(e){grip(e);if(e.touches.length===1)moved=false;},{passive:true});
  v.addEventListener('touchmove',function(e){if(!g)return;e.preventDefault();var q=pts(e);
    if(q.d&&g.q.d){z=g.z;tx=g.tx;ty=g.ty;zoom(g.z*q.d/g.q.d,g.q.x,g.q.y);tx+=q.x-g.q.x;ty+=q.y-g.q.y;moved=true;apply();return;}
    if(Math.hypot(q.x-g.q.x,q.y-g.q.y)>8)moved=true;
    if(!q.d&&!g.q.d&&g.z>1){tx=g.tx+q.x-g.q.x;ty=g.ty+q.y-g.q.y;apply();}},{passive:false});
  v.addEventListener('touchend',function(e){if(e.touches.length){grip(e);return;}g=null;if(z<1.05)zoom(1);},{passive:true});
  v.addEventListener('click',function(e){
    if(moved){moved=false;return;}
    if(!touch){close();return;}
    if(tapT){clearTimeout(tapT);tapT=0;zoom(z>1?1:2.5,e.clientX,e.clientY);return;}
    tapT=setTimeout(function(){tapT=0;close();},280);});
  document.addEventListener('keydown',key,true);window.addEventListener('resize',apply);document.body.appendChild(v);}
// The prompt's text with the agents' "[Image #1]" placeholders out, the images being in the bubble
// (DeckTurnImages.displayText).
var PLACEHOLDER=/\[Image #?\d+\]|\[图片\]/gi;
function displayText(text,count){
  if(!count||text.indexOf('[')<0)return text;
  var ms=[],m,re=new RegExp(PLACEHOLDER.source,'gi');while((m=re.exec(text)))ms.push(m);if(!ms.length)return text;
  var ord={},out='',cur=0;ms.forEach(function(x){if(ord[x[0]]==null)ord[x[0]]=Object.keys(ord).length+1;});
  ms.forEach(function(x,k){
    out+=text.slice(cur,x.index);cur=x.index+x[0].length;
    var before=out.trim(),after=text.slice(cur),onlyPh=!after.replace(new RegExp(PLACEHOLDER.source,'gi'),'').trim();
    if(count>1&&before&&!onlyPh)out+='[图'+(ord[x[0]]||k+1)+']';
    else if(text[cur]===' ')cur++;
    else if(/ $/.test(out))out=out.slice(0,-1);
  });
  return (out+text.slice(cur)).trim();
}

// ── Turns (DeckTimelineTurnRow) ──
// A prompt; `opts`: {images, pane, note (the queued line), noteClass, actions (nodes beside the copy
// button, for the composer's 编辑 / 立即发送)}.
// A prompt sent with a handoff shows as the request it carries (DeckHandoffPrompt): the summary
// repeats the conversation above it. The English header with its mark (handoffPrompt), or the
// Chinese pair Deck wrote before 2026-12-19, which conversations on disk still hold.
var HANDOFF_HEAD='[Context handoff from ',HANDOFF_MARK='[Current request]';
var HANDOFF_FORMS=[[HANDOFF_HEAD,HANDOFF_MARK],['[上下文交接 · 来自 ','[当前请求]']];
function handoffRequest(text){
  var t=trim(text),form=HANDOFF_FORMS.filter(function(f){return t.indexOf(f[0])===0;})[0];if(!form)return null;
  var mark='\n'+form[1],at=t.lastIndexOf(mark);if(at<0)return null;var r=trim(t.slice(at+mark.length));return r||null;
}
// Quotes Deck put ahead of a prompt (DeckSentPrompt.parse): "> Quoting X's reply:" blocks (or the
// Chinese "> 引用 X 的回复：" ones from before 2026-12-19), each followed by a blank line; null for
// any other text. Each form: its heading (groups mine, author, excerpt, from in `at`), its two
// origins and the name of an unknown earlier agent.
var QUOTE_FORMS=[
  {head:/^Quoting (part of )?(?:(my earlier message)|(.+?)'s reply)(?: \(from (.+)\))?:$/,at:[2,3,1,4],
   earlier:/^this conversation with (.+), before the agent was switched$/,thread:/^another conversation(?: “(.*)”)?(?: with (.+))?$/,unknown:'the previous agent'},
  {head:/^引用(?:(我之前的消息)| (.*?) 的回复)(中的一段)?(?:（出自(.+)）)?：$/,at:[1,2,3,4],
   earlier:/^本会话切换 agent 之前与 (.*) 的对话$/,thread:/^另一个会话(?:「(.*)」)?(?:中与 (.*) 的对话)?$/,unknown:'上一个 agent'}];
function sentPrompt(text){
  var start=String(text||'').replace(/^[ \n\r\t]+/,'');if(start.indexOf('> Quoting ')!==0&&start.indexOf('> 引用')!==0)return null;
  var lines=start.replace(/\r\n/g,'\n').split('\n'),i=0,quotes=[];
  while(i<lines.length&&lines[i].indexOf('> ')===0){
    var f=null,m=null;QUOTE_FORMS.some(function(x){m=x.head.exec(lines[i].slice(2));f=x;return !!m;});if(!m)break;
    var mine=m[f.at[0]],who=m[f.at[1]],part=m[f.at[2]],from=m[f.at[3]],origin=null;
    if(from){var e=f.earlier.exec(from),o=f.thread.exec(from);
      if(e)origin={earlier:e[1]===f.unknown?'':e[1]};else if(o)origin={thread:o[1]||''};else return null;}
    i++;var body=[];while(i<lines.length&&lines[i][0]==='>'){body.push(lines[i].indexOf('> ')===0?lines[i].slice(2):lines[i].slice(1));i++;}
    var quoted=trim(body.join('\n'));if(!quoted)return null;
    quotes.push({text:quoted,author:mine?'你':who||'',excerpt:!!part,origin:origin});
    if(i>=lines.length)break;if(trim(lines[i]))return null;i++;
  }
  if(!quotes.length)return null;
  return {quotes:quotes,text:trim(lines.slice(i).join('\n'))};
}
// The card's label (deckQuoteCardHeading).
function quoteHeading(q){
  var what=(q.excerpt?'引用 {0} 的片段':'引用 {0} 的消息').replace('{0}',q.author);
  if(q.origin&&q.origin.earlier!=null)return what+' · 切换前与 '+(q.origin.earlier||'上一个 agent')+' 的对话';
  if(q.origin&&q.origin.thread!=null)return what+(trim(q.origin.thread)?' · 来自「'+trim(q.origin.thread)+'」':' · 来自另一个会话');
  return what;
}
// A quote at the top of a sent prompt's bubble (DeckSentQuoteCard): accent bar, who wrote it, the
// passage's first 3 lines, 展开全部 / 收起 when it is longer.
function sentQuoteCard(q){
  var card=el('div','dw-squote'),body=el('div');card.appendChild(el('i'));card.appendChild(body);
  var lead=q.text.split('\n').map(function(l){return l.trim();}).filter(Boolean),long=lead.length>3||lead.slice(0,3).join('').length>150,open=false;
  function draw(){
    body.textContent='';body.appendChild(el('b',null,quoteHeading(q)));
    body.appendChild(el('p',open?'open':null,open?q.text:lead.slice(0,3).join('\n')));
    if(long){var t=el('button');t.type='button';t.title=D(open?'Collapse the quote':'Show the whole quote');t.appendChild(el('span',null,D(open?'Collapse':'Show all')));t.appendChild(ic(open?'chevron.up':'chevron.down',8));
      t.addEventListener('click',function(e){e.stopPropagation();steady(card,!open,function(){open=!open;draw();});});body.appendChild(t);}
  }
  draw();return card;
}
// An image the composer uploaded goes to the agent as `@<its temporary path>` (the server's
// attachments::dir, …/FugueWeb-pasted/…): the prompt's bubble shows the image (imageStrip), not
// the path; the copied text keeps it.
var UPLOAD_REF=/(^|\s)@(?:"([^"\n]*\/FugueWeb-pasted\/[^"\n]+)"|(\S*\/FugueWeb-pasted\/\S+))/g;
function withoutUploads(text){
  if(text.indexOf('FugueWeb-pasted')<0)return text;
  return text.replace(UPLOAD_REF,function(m,lead,quoted,bare,at,all){return !IMG_EXT.test(quoted||bare)?m:lead===' '&&all[at+m.length]===' '?'':lead;}).replace(/^\s+/,'');
}
// The image files a prompt shows: those the server found, and what this page uploaded for one the
// agent has not logged yet.
function promptFiles(text,opts){
  var list=(opts.named||[]).filter(function(f){return text.indexOf(f.path)>=0;});
  Object.keys(uploads).forEach(function(path){if(text.indexOf(path)>=0&&!list.some(function(f){return f.path===path;}))list.push({path:path,id:'upload|'+path});});
  return list;
}
function userRow(text,opts){
  opts=opts||{};text=handoffRequest(text)||text;var images=opts.images||[],shown=withoutUploads(displayText(text||'',images.length)),sent=sentPrompt(shown);
  var row=el('div','dw-turn dw-user'),bubble=el('div','dw-bubble'+(images.length&&!shown?' img':'')+(sent?' quoted':''));
  if(sent){sent.quotes.forEach(function(q){bubble.appendChild(sentQuoteCard(q));});if(sent.text)bubble.appendChild(el('div',null,sent.text));}
  else if(shown||!images.length)bubble.appendChild(el('div',null,shown));
  if(images.length)bubble.appendChild(imageGrid(opts.pane,images,images.length>1&&shown.indexOf('[图')>=0));
  // Images the prompt attached or named, under the bubble (a prompt of uploaded images alone: no bubble).
  var named=imageStrip(text,opts.pane,true,promptFiles(text,opts));
  if(sent||shown||images.length||!named)row.appendChild(bubble);
  if(named)row.appendChild(named);
  var under=el('div','dw-under'),acts=el('span','dw-acts');
  if(opts.note){var n=el('span',(opts.noteClass||'dw-queued')+(opts.actions?'':' swap'));if(opts.noteClass!=='err')n.appendChild(ic('clock',10));n.appendChild(document.createTextNode(opts.note));under.appendChild(n);}
  acts.appendChild(copyButton(text,'Copy this message'));(opts.actions||[]).forEach(function(a){acts.appendChild(a);});
  if(opts.actions)under.insertBefore(acts,under.firstChild);else under.appendChild(acts);
  row.appendChild(under);return row;
}
function turnNode(ctx,turn,live){
  if(turn.kind==='user'){
    // A prompt the agent holds in its queue: the chrome's 编辑 / 立即发送 beside the copy button.
    var queued=/^deck-queued-/.test(turn.id);
    return userRow(turn.text,{images:turn.images,named:turn.named,pane:ctx.from||ctx.pane,note:queued?F('Queued: {0} takes it after the current step',ctx.agent):'',actions:queued&&ctx.queuedActions?ctx.queuedActions(turn.text||'',turn):undefined});
  }
  if(turn.kind==='command'){
    var c=el('div','dw-turn dw-cmd'),line=el('div'),slash=/^\//.test(turn.text||'');
    if(!slash)line.appendChild(el('span','p','$'));line.appendChild(el('span','t'+(slash?' slash':''),turn.text||''));line.appendChild(copyButton(turn.text||''));c.appendChild(line);
    if(turn.output)c.appendChild(el('div','o',turn.output));return c;
  }
  if(turn.kind==='system'){var s=el('div','dw-turn dw-sys');s.appendChild(ic('exclamationmark.triangle.fill',11.5));s.appendChild(el('span',null,turn.text||''));s.appendChild(copyButton(turn.text||''));return s;}
  if(turn.kind==='notice')return el('div','dw-turn dw-notice',turn.text||'');
  var box=el('div','dw-turn dw-asst');fillTurn(box,ctx,turn,live);return box;
}
// An answer drawn, or drawn again as its agent works on it: what did not change in it stays as it is,
// with its layout, the text selected in it and what is scrolled in it, and only what is new is made.
function fillTurn(box,ctx,turn,live){
  var segs=segments(turn),liveTail=live&&!trim(turn.text),old={},want=[],drawn=!!box.firstChild;
  for(var n=box.firstElementChild;n;n=n.nextElementSibling)if(n._seg)old[n._seg.id]=n;
  segs.forEach(function(seg,k){
    var isLive=liveTail&&k===segs.length-1,had=old[seg.id],node=had&&had._seg.kind===seg.kind?had:null;
    if(!node){
      node=seg.kind==='work'?workCluster(ctx,seg,isLive):seg.kind==='remark'?el('div','dw-remark'):markdown(seg.text,ctx.from||ctx.pane,seg.named);
      if(seg.kind==='remark')node.appendChild(markdown(seg.text,ctx.from||ctx.pane,seg.named));
      watch(node,drawn||segs.length-k<=NEAR_FIRST);
    }else if(seg.kind==='work'){if(node._live!==isLive||node._seg.items.length!==seg.items.length||!seg.items.every(function(it,i){return sameItem(node._seg.items[i],it);}))fillWork(node,ctx,seg,isLive);}
    else if(node._seg.text!==seg.text||JSON.stringify(node._seg.named)!==JSON.stringify(seg.named))fillText(seg.kind==='remark'?node.firstChild:node,markdown(seg.text,ctx.from||ctx.pane,seg.named));
    node._seg=seg;want.push(node);
  });
  if(trim(turn.text)){
    var acts=box._under;
    if(!acts||acts._text!==turn.text){
      // DeckAssistantChunkRow's footer: the agent's name at the left, 引用 and 复制 at the right, on hover.
      acts=box._under=el('div','dw-under');acts._text=turn.text;acts.appendChild(el('span','who',ctx.agent||''));acts.appendChild(el('span','sp'));
      var q=el('button','dw-act');q.type='button';q.title=D('Quote in the next message (only the selected part when text is selected)');q.appendChild(ic('quote.opening',10.5));q.appendChild(el('span',null,D('Quote')));
      q.addEventListener('click',function(){if(ctx.onQuote)ctx.onQuote(turn.text,turn);});
      acts.appendChild(q);acts.appendChild(copyButton(turn.text,'Copy this reply'));
    }
    want.push(acts);
  }
  place(box,want);
}
// A text that grew: the blocks it still starts with stay.
function fillText(md,fresh){
  var a=Array.prototype.slice.call(md.childNodes),b=Array.prototype.slice.call(fresh.childNodes),i=0;
  while(i<a.length&&i<b.length&&a[i].isEqualNode(b[i]))i++;
  a.slice(i).forEach(function(n){md.removeChild(n);});b.slice(i).forEach(function(n){md.appendChild(n);});
}

// ── Reading: the end of the log, polled; earlier pages; what is shown kept as Deck keeps it ──
// `s` is the pane's record in Deck mode's store: s.t (shown), s.raw (the server's last answer),
// s.hash, s.err, s.loadingEarlier. A conversation nothing of which is held comes as its last turns
// first (t.partial), enough to fill the window; the next read brings the rest.
var MAX_KEPT=400;
function isHead(id){return /-a-head$/.test(id)||/-a-head-/.test(id);}
// DeckStore.keepingEarlierTurns: the turns shown before the first one read stay above it.
function keeping(read,shown){
  var fresh=read.turns.slice();if(fresh.length>1&&isHead(fresh[0].id))fresh.shift();
  if(!shown||!shown.turns.length||!fresh.length||shown.source!==read.source||shown.source_path!==read.source_path)return read;
  var first=fresh[0].id,overlap=-1;for(var i=0;i<shown.turns.length;i++){if(shown.turns[i].id===first){overlap=i;break;}}
  if(overlap<=0)return read;
  var loaded=!!shown.earlier_loaded,earlier=shown.turns.slice(0,overlap),kept=earlier.slice(Math.max(0,earlier.length-(loaded?overlap:Math.max(0,MAX_KEPT-fresh.length))));
  var merged={};Object.keys(read).forEach(function(k){merged[k]=read[k];});
  merged.turns=kept.filter(function(t){return !/^deck-queued-/.test(t.id);}).concat(fresh);
  merged.earlier_loaded=shown.earlier_loaded;
  merged.earlier_offset=kept.length===overlap?shown.earlier_offset:(merged.turns[0]&&merged.turns[0].at!=null?merged.turns[0].at:read.earlier_offset);
  return merged;
}
// A patch against the last answer (web_terminal_deck.rs): turns by id, or grown by steps.
function patched(old,p){
  var byId={};(old.turns||[]).forEach(function(t){byId[t.id]=t;});
  var out={};Object.keys(p).forEach(function(k){out[k]=p[k];});
  out.turns=(p.turns||[]).map(function(t){
    if(typeof t==='string')return byId[t];
    if(t.keep!=null&&byId[t.id]){var n={};Object.keys(t).forEach(function(k){if(k!=='keep')n[k]=t[k];});n.steps=(byId[t.id].steps||[]).slice(0,t.keep).concat(t.steps||[]);return n;}
    return t;
  }).filter(Boolean);
  return out;
}
var stats={full:0,patch:0,same:0,bytes:0};
// Each read of a pane has a generation: a read started after it (the page gave up waiting for
// this one) wins, and this one's answer, should it still come, is dropped instead of putting an
// older conversation back. `done` is called once, never for a dropped answer.
// `ahead`: read before it is opened, its last turns are enough.
function fetch(pane,s,done,ahead){
  var gen=s.gen=(s.gen||0)+1,tail=!s.raw||!!ahead&&!!s.raw.partial;
  P.api('POST',{action:'deckTranscript',pane:pane,have:s.hash||undefined,slim:true,tail:tail?(P.isDesktopDocked()?300:120):undefined},function(){
    // Still coming: a slow answer is waited for, not read again from its start.
    if(s.gen===gen&&s.reading)s.reading=Date.now();
  }).then(function(j){
    if(s.gen!==gen)return;
    stats[j.same?'same':j.patch?'patch':'full']++;
    if(j.same){done(false);return;}
    var read=j.patch&&s.raw&&j.base===s.hash?patched(s.raw,j.patch):j.transcript;
    if(!read){s.hash='';done(false);return;}
    var next=keeping(read,s.t);
    // The hash goes with the conversation it names: set before a read that then failed, the
    // server answered "same" from then on and the page never had the conversation.
    s.raw=read;s.hash=j.hash;s.err='';s.t=next;
    done(true);
  },function(e){
    if(s.gen!==gen)return;
    s.err=G._wbWhy(e);done(true);
  }).catch(function(e){P.log('deck:fetch',e);});
}
// "加载更早的记录": the part of the log before the first turn shown, put above it.
function loadEarlier(pane,s,done){
  var t=s.t;if(!t||t.earlier_offset==null||s.loadingEarlier)return;
  var before=t.earlier_offset;s.loadingEarlier=true;done();
  P.api('POST',{action:'deckTranscript',pane:pane,before:before,slim:true}).then(function(j){
    // Put above the conversation as it is now, not as it was at the start: with an agent at work it
    // is read again each second, and what came was thrown away each time (user report 2026-12-30).
    // Only when it still starts where this part ends (DeckStore.loadEarlierTurns).
    var page=j.page||{turns:[]},was=t;t=s.t;if(!t||t.source!==was.source||t.source_path!==was.source_path||t.earlier_offset!==before)return;
    var ids={};t.turns.forEach(function(x){ids[x.id]=1;});
    var merged={};Object.keys(t).forEach(function(k){merged[k]=t[k];});
    merged.turns=(page.turns||[]).filter(function(x){return !ids[x.id];}).concat(t.turns);
    merged.earlier_offset=page.earlier_offset!=null?page.earlier_offset:null;merged.earlier_loaded=true;
    s.t=merged;
  }).catch(function(e){P.log('deck:earlier',e);}).then(function(){s.loadingEarlier=false;done();});
}
function hasEarlier(t){return !!t&&!t.partial&&t.earlier_offset!=null&&/^track_a/.test(t.source||'');}
// The turns shown with their tools whole, for a conversation that leaves its log (carry): as the
// server has them now, or as they are held when that is too much to keep or takes too long.
function wholeTurns(pane,s){
  var held0=(s.t||{}).turns||[];
  return Promise.race([P.api('POST',{action:'deckTranscript',pane:pane}).then(function(j){
    var turns=j.transcript?keeping(j.transcript,s.t).turns:held0;return JSON.stringify(turns.slice(-200)).length<800000?turns:held0;
  }).catch(function(e){P.log('deck:whole',e);return held0;}),new Promise(function(ok){setTimeout(function(){ok(held0);},4000);})]);
}

// ── Drawing: the turns into the column, each turn's node kept while the turn is the same ──
var nodeCache={};
// ── The view of the conversation ──
// The scroller runs from its end: a column-reverse box round the one column, so its scrollTop is 0 at
// the end and negative above it. What is above the view can change its height without moving what the
// reader sees, and a view at the end stays there while the conversation grows, with nothing for the
// page to do. A scroller that runs from its start moved with every height above the view: a turn out
// of view has an estimated height (content-visibility), and Safari does not keep the view in place
// when the real one comes (it has no overflow-anchor). There a fling up a long conversation jumped
// past most of it (iOS 26.3 Simulator, 2026-12-22: 12 jumps in 10 flings, 136 rows never shown), and
// the page had to go after an end that moved away (user reports 2026-12-19, -20 and -21).
var NEAR=24,holdEnd=true,own=0,jumpBtn=null,jumpScroll=null,places={},renderedPane=null,restorePending=false,lastPane=null;
function gapOf(sc){return Math.max(0,-sc.scrollTop);}
// A position the page sets, told from the reader's scrolling by `own`.
function goTo(sc,top){sc.scrollTop=top;own=sc.scrollTop;}
// A scroller in the reader's hand: a finger on it, the glide after the finger, a wheel or trackpad
// turning. Nothing is drawn in it meanwhile (settled): the rows under the finger stay the ones it is
// on, and no position is set, which ends iOS's glide or is carried on from the glide's own.
var hand=G._wbList.hand,place=G._wbList.place;
var held=null,pinUntil=0,markTimer=0;
function moving(){return !!held&&held.moving();}
// The rows at the top of the view, from the innermost out, and where they are. hold() puts the first
// of them still in the page back there: after a drawing, and when a height below them changed by
// itself (an image that loaded, a card over the composer), for a reader above the end. Browsers with
// overflow-anchor have done it by then; Safari does not.
var seen=null;
function mark(){
  seen=null;clearTimeout(markTimer);var sc=jumpScroll;if(!sc||!sc.clientHeight)return;
  var top=sc.getBoundingClientRect().top,n=sc.firstElementChild,at=[];
  for(var d=0;n&&d<5&&!/(^| )dw-sh( |$)/.test(n.className);d++){
    var hit=null;for(var k=n.firstElementChild;k&&!hit;k=k.nextElementSibling){var r=k.getBoundingClientRect();if(r.height&&r.bottom>top+1)hit=[k,r.top-top];}
    if(hit)at.unshift(hit);n=hit&&hit[0];
  }
  if(at.length)seen=at;
}
function hold(){
  var sc=jumpScroll;if(!seen||!sc||holdEnd||moving())return;
  var at=seen.filter(function(x){return x[0].isConnected;})[0];if(!at)return;
  var d=at[0].getBoundingClientRect().top-sc.getBoundingClientRect().top-at[1];if(Math.abs(d)>=.5)goTo(sc,sc.scrollTop+d);
}
// What the reader opens or closes stays where it is on screen, and what follows makes room or closes
// up; fn() changes it and returns the node now in its place. Opening something lets go of the end.
function steady(node,opens,fn){
  var sc=node.closest('.dw-scroll'),top=node.getBoundingClientRect().top,now=fn()||node;
  if(!sc||sc!==jumpScroll)return now;
  var d=now.getBoundingClientRect().top-top;if(Math.abs(d)>=.5)goTo(sc,sc.scrollTop+d);
  own=sc.scrollTop;holdEnd=!opens&&gapOf(sc)<=NEAR;mark();syncJump();return now;
}
function syncJump(){var far=!!lastPane&&!holdEnd&&gapOf(jumpScroll)>72;if(jumpBtn.hidden===far)jumpBtn.hidden=!far;}
// Where the reader is, from the scroller. A position the page set says nothing about the reader.
function sync(){
  var sc=jumpScroll,now=Date.now();if(!sc)return;
  // The button to the end was pressed: what is left of a glide does not take the view away again.
  if(now<pinUntil&&!held.touching()&&gapOf(sc)>0)goTo(sc,0);
  if(sc.scrollTop!==own){own=null;holdEnd=gapOf(sc)<=NEAR;seen=null;clearTimeout(markTimer);if(!holdEnd)markTimer=setTimeout(function(){held.settled(mark);},160);}
  syncJump();
}
// The reader comes to the top of what is loaded: the records before it are read by themselves.
var wantEarlier=null,earlierAt=0;
function nearTop(){
  var sc=jumpScroll;if(!wantEarlier||Date.now()-earlierAt<4000||sc.scrollHeight-sc.clientHeight-gapOf(sc)>3*sc.clientHeight)return;
  var read=wantEarlier;wantEarlier=null;earlierAt=Date.now();read();
}
function attachScroll(sc,col){
  if(jumpScroll===sc||!sc||!sc.parentNode)return;jumpScroll=sc;
  var host=sc.parentNode;if(getComputedStyle(host).position==='static')host.style.position='relative';
  jumpBtn=el('button','dw-jump');jumpBtn.type='button';jumpBtn.hidden=true;jumpBtn.setAttribute('aria-label',D('Scroll to the bottom'));jumpBtn.appendChild(ic('arrow.down',12));
  jumpBtn.addEventListener('click',function(){toEnd(sc,true);});
  host.appendChild(jumpBtn);
  held=hand(sc);
  ['touchstart','wheel'].forEach(function(k){sc.addEventListener(k,function(){pinUntil=0;},{passive:true});});
  sc.addEventListener('scroll',function(){sync();if(own===null)nearTop();},{passive:true});
  if(typeof ResizeObserver!=='undefined'){var ro=new ResizeObserver(function(){hold();syncJump();});ro.observe(col);ro.observe(sc);}
  if(typeof IntersectionObserver!=='undefined')nearby=new IntersectionObserver(function(list){list.forEach(function(e){setNear(e.target,e.isIntersecting,e.boundingClientRect.height);});},{root:sc,rootMargin:'1200px 0px'});
  if(typeof IntersectionObserver!=='undefined')nearImages=new IntersectionObserver(sawImages,{root:sc,rootMargin:'1200px 0px'});
}
// Whether the conversation shown for `pane` follows its end (one not drawn yet does). A scroll whose
// event has not come yet counts.
function following(pane){sync();return pane!==lastPane||holdEnd;}
// To the end of the conversation, and held there. `pressed`: by the reader, perhaps while the view
// still glides, and iOS's glide overrides a position set while it runs (the button did nothing then,
// user report 2026-12-21). A scroller that cannot scroll for a frame drops its glide.
function toEnd(sc,pressed){
  holdEnd=true;seen=null;
  if(held&&(held.gliding()||pressed&&Date.now()-held.at<8000)){held.drop();pinUntil=Date.now()+600;sc.style.overflowY='hidden';void sc.offsetHeight;requestAnimationFrame(function(){sc.style.overflowY='';if(holdEnd)goTo(sc,0);syncJump();});}
  goTo(sc,0);if(jumpBtn)syncJump();
}
// After a thread was switched to: the rows its reader had left at the top of the view, when it was
// left above the end (Deck's bookmarks). For the chrome's drawConv, which otherwise goes to the end;
// `atEnd`: it goes to the end all the same (a phone), the switch is over.
function restorePlace(sc,pane,atEnd){
  if(!restorePending||pane!==renderedPane)return false;restorePending=false;
  var p=places[pane];if(atEnd||!p)return false;
  holdEnd=false;seen=p;hold();syncJump();return true;
}
// Another thread is about to be shown: this one's place, and the size of each of its turns, which the
// browser forgets once they are out of the page.
function leaving(col){
  if(!renderedPane)return;var pane=renderedPane;renderedPane=null;
  sync();if(!holdEnd)mark();if(holdEnd)delete places[pane];else if(seen)places[pane]=seen;
  var near=Array.prototype.slice.call(col.querySelectorAll('.dw-near')),h=near.map(function(n){return n.offsetHeight;});
  near.forEach(function(n,i){setNear(n,false,h[i]);});
}
// Near the view (1200 px) a turn, and each run of steps and each text in it, is laid out and painted;
// farther away content-visibility:auto skips it, at the size it had. Left to Safari alone, what it
// skipped came into view blank and was drawn a frame later, and so was every node just made: with an
// agent at work, whose turn was made anew each second, the whole conversation went blank for a frame
// or two every second (screen recording of the iOS 26.3 Simulator, 2026-12-22).
var nearby=null,NEAR_FIRST=12;
function setNear(n,near,h){
  if(near===n.classList.contains('dw-near'))return;
  if(!near&&h>0)n.style.containIntrinsicSize='auto '+Math.round(h)+'px';
  n.classList.toggle('dw-near',near);
}
// A node just made: near from the start when `near`, then as the reader moves.
function watch(n,near){if(near)n.classList.add('dw-near');if(nearby)nearby.observe(n);return n;}
// `want` as the children of `parent`; those already there are never moved.
function render(col,s,ctx){
  attachScroll(col.parentNode,col);
  // `again`: the same conversation drawn again; else its last turns are what shows.
  var again=ctx.pane===renderedPane;if(!again){leaving(col);renderedPane=ctx.pane;}restorePending=!again;
  lastPane=ctx.pane;ctx.s=s;
  var t=s.t,cache=nodeCache[ctx.pane]||(nodeCache[ctx.pane]={}),fresh={},want=[],turns=t?t.turns:[],last=turns.length-1;
  // The turns before the first one shown are made later (fill).
  var from=again?Math.max(0,firstShown(col,cache,turns)):0,rest=from>0||!!t&&!!t.partial;
  // The conversations earlier agents held in this tab, each closed by the line naming the switch.
  carriedOf(ctx.pane).forEach(function(seg){
    seg.turns.forEach(function(turn){var id='carried-'+seg.id+'-'+turn.id,hit=cache[id];
      if(!hit){var shown={};Object.keys(turn).forEach(function(k){shown[k]=turn[k];});shown.id=id;hit={n:watch(turnNode({pane:ctx.pane,from:seg.pane,agent:seg.agentName,onQuote:ctx.onQuote},shown,false))};}
      fresh[id]=hit;want.push(hit.n);});
    var did='carried-divider-'+seg.id,dh=cache[did]||{n:carriedDivider(seg)};fresh[did]=dh;want.push(dh.n);
  });
  if(hasEarlier(t)||rest){
    var b=cache['#earlier'],loading=rest||!!s.loadingEarlier;
    if(!b||b._loading!==loading){b=el('button','dw-earlier');b.type='button';b._loading=b.disabled=loading;
      b.appendChild(ic(loading?'ellipsis':'arrow.up',10));b.appendChild(el('span',null,D(loading?'Loading earlier records…':'Load earlier records')));
      b.addEventListener('click',function(){loadEarlier(ctx.pane,s,ctx.redraw);});}
    fresh['#earlier']=b;want.push(b);
  }
  wantEarlier=hasEarlier(t)&&!rest&&!s.loadingEarlier?function(){loadEarlier(ctx.pane,s,ctx.redraw);}:null;
  turns.forEach(function(turn,k){
    if(k<from)return;
    var live=!!ctx.working&&k===last&&turn.kind==='assistant',hit=cache[turn.id];
    if(hit&&(hit.agent!==ctx.agent||hit.turn.kind!==turn.kind))hit=null;
    if(hit&&turn.kind==='assistant'){if(hit.turn!==turn||hit.live!==live)fillTurn(hit.n,ctx,turn,live);}
    else if(hit&&hit.turn!==turn&&JSON.stringify(hit.turn)!==JSON.stringify(turn))hit=null;
    if(!hit)hit={n:watch(turnNode(ctx,turn,live)),agent:ctx.agent};
    if(!again&&last-k<4)setNear(hit.n,true);
    hit.turn=turn;hit.live=live;fresh[turn.id]=hit;want.push(hit.n);
  });
  nodeCache[ctx.pane]=fresh;
  (ctx.tail||[]).forEach(function(n){want.push(n);});
  // While the agent works, or compacts its context (which it does not log until it is done), and
  // what it runs in the background.
  var end=endNode(ctx,t);if(end)want.push(end);
  // A node new in a conversation on screen shows at once.
  if(again)want.forEach(function(n){if(!n.isConnected&&n.classList.contains('dw-turn'))n.classList.add('dw-near');});
  place(col,want);
  if(from)fill(col);
}
// The first of `turns` in the page; -1: none is.
function firstShown(col,cache,turns){return turns.findIndex(function(x){var hit=cache[x.id];return !!hit&&hit.n.parentNode===col;});}
// The turns before the first one shown are made above it a few a frame, the nearest first: nothing on
// screen moves for them, a frame is not held up by a long conversation, and a glide up goes on into
// them (the rest of a drawing waits until the view rests). Not before `quietUntil`.
var filling=false,quietUntil=0;
function fill(col){
  if(filling)return;filling=true;
  setTimeout(function(){requestAnimationFrame(function(){
    filling=false;
    // Not for a phone's list over it: drawing it when it is opened again goes on.
    var ctx=lastCtx,cache=ctx&&nodeCache[ctx.pane],turns=ctx&&ctx.pane===renderedPane&&ctx.s.t&&ctx.s.t.turns;if(!turns||offScreen(col))return;
    var i=firstShown(col,cache,turns),next=i>0&&cache[turns[i].id].n,until=performance.now()+8;if(!next)return;
    // One that throws is tried again when the conversation is drawn next, as one that is drawn there.
    try{do{var turn=turns[--i],hit=cache[turn.id]={n:watch(turnNode(ctx,turn,false)),agent:ctx.agent,turn:turn,live:false};col.insertBefore(hit.n,next);next=hit.n;}while(i&&performance.now()<until);}
    catch(e){P.log('deck:fill',e);return;}
    if(i)fill(col);else ctx.redraw();
  });},Math.max(0,quietUntil-Date.now()));
}
// What is above the first turn shown now, for a drawing that waits until the reader's scrolling rests.
function above(col,pane){
  var cache=nodeCache[pane],ctx=lastCtx;
  if(cache&&ctx&&ctx.pane===pane&&pane===renderedPane&&ctx.s.t&&firstShown(col,cache,ctx.s.t.turns)>0)fill(col);
}
var stripNode=null,stripTimer=0,stripClock=null;
// On a phone showing the list the conversation is off screen: its clocks wait (the conversation is
// drawn again when it is opened).
function offScreen(n){return !!(n.closest&&n.closest('#deck.phone:not(.on-thread)'));}
// The agent at work (liveWorkingStrip): the brain, "思考中" and the time since it started.
// A request Claude retries is said as Deck says it (amber); compacting has its own words.
function workingStrip(ctx,t){
  var retry=ctx.working&&t&&t.api_retry,compacting=t&&t.compacting,kind=retry?'retry':compacting?'compact':'think';
  if(!stripNode||stripNode._kind!==kind||stripNode._text!==retry){
    var fresh=el('div','dw-live'+(retry?' retry':''));fresh._kind=kind;fresh._text=retry;
    fresh.appendChild(ic(retry?'wifi.exclamationmark':compacting?'arrow.down.right.and.arrow.up.left':'brain',10.5));
    fresh.appendChild(el('span',null,retry||D(compacting?'Compacting context…':'Thinking…')));fresh.appendChild(el('span','t'));
    if(stripNode&&stripNode.parentNode)stripNode.parentNode.replaceChild(fresh,stripNode);stripNode=fresh;
  }
  // The whole answer: what the agent puts out on the way, a question or an approval does not start
  // it again. While nobody says when it began, the strip keeps what it counted from.
  if(ctx.answeringSince||!stripClock||stripClock.pane!==ctx.pane)stripClock={pane:ctx.pane,since:ctx.answeringSince||Date.now()};
  var since=stripClock.since;
  function tick(){var sec=Math.max(0,Math.round((Date.now()-since)/1000));stripNode.lastChild.textContent=sec<60?sec+'s':Math.floor(sec/60)+'m '+(sec%60)+'s';}
  tick();clearInterval(stripTimer);stripTimer=setInterval(function(){if(!stripNode.isConnected){clearInterval(stripTimer);return;}if(!offScreen(stripNode))tick();},1000);
  return stripNode;
}

// ── Carried history (DeckCarriedSegment): when this page hands a tab to another agent, the
// earlier agent's conversation stays above the new one's, closed by "A → B time". Kept per tab
// in the browser (Deck keeps it per Mac), at most 200 turns a segment and about 1.5 MB in all. ──
var CARRY_KEY='fugue.deck.carried',carried=null;
function carriedAll(){if(carried)return carried;try{carried=JSON.parse(localStorage.getItem(CARRY_KEY)||'{}')||{};}catch(_e){carried={};}return carried;}
function carriedOf(pane){return (carriedAll()[pane]||[]);}
function saveCarried(){
  var all=carriedAll(),json=JSON.stringify(all);
  // Oldest tabs' history goes first when it grows past the budget.
  while(json.length>1500000){var oldest=null;Object.keys(all).forEach(function(k){var at=all[k][0]&&all[k][0].switchedAt||0;if(oldest==null||at<all[oldest][0].switchedAt)oldest=k;});if(oldest==null)break;delete all[oldest];json=JSON.stringify(all);}
  try{localStorage.setItem(CARRY_KEY,json);}catch(e){P.log('deck:carried',e);}
}
// `from`'s conversation (and what it carried) above `to`'s, after a switch from `fromName` to `toName`.
function carry(from,to,turns,fromName,toName){
  if(!to||from===to)return;var all=carriedAll(),segs=(all[from]||[]).slice();
  var shown=(turns||[]).filter(function(x){return !/^deck-queued-/.test(x.id);}).slice(-200);
  if(shown.length)segs.push({id:Date.now().toString(36)+Math.random().toString(36).slice(2,6),agentName:fromName||'',nextAgentName:toName||'',switchedAt:Date.now(),pane:from,turns:shown});
  if(!segs.length)return;all[to]=segs;delete all[from];saveCarried();
}
function carriedDivider(seg){
  var row=el('div','dw-turn dw-carried'),mid=el('span');row.title=F('Switched this tab from {0} to {1}; above is the conversation before the switch',seg.agentName,seg.nextAgentName);
  mid.appendChild(ic('arrow.left.arrow.right',10));mid.appendChild(el('b',null,seg.agentName+' → '+seg.nextAgentName));
  var d=new Date(seg.switchedAt);mid.appendChild(el('span',null,d.toLocaleTimeString([],{hour:'numeric',minute:'2-digit'})));
  row.appendChild(mid);return row;
}

// The end of the conversation (DeckConversationView.conversationEnd): the working strip, and what
// the agent runs apart from its own turn. Claude Code waiting on its subagents is said instead of
// "思考中"; under "思考中" the background work runs beside it; after the turn, what still runs.
var endBox=null,endKey='',endTimer=0,lastCtx=null;
// On a phone the background work folds to one line with the working strip: a long list of tasks
// stays pinned over the conversation. The last choice made on this phone, for every conversation.
var FOLD_KEY='fugue.deck.workFolded',workFolded=false;
try{workFolded=localStorage.getItem(FOLD_KEY)==='1';}catch(_e){}
// The heading that folds it: both strips' lines, one line when folded (CSS), the same node through it.
function foldHead(){
  var b=el('button','dw-fd');b.type='button';b.setAttribute('aria-expanded',String(!workFolded));
  // The composer keeps the keyboard.
  b.addEventListener('mousedown',function(e){e.preventDefault();});
  b.addEventListener('click',function(){
    // A reader above the end keeps the rows at the top of the view; a view at the end stays there.
    sync();if(!holdEnd)mark();
    workFolded=!workFolded;try{localStorage.setItem(FOLD_KEY,workFolded?'1':'0');}catch(e){P.log('deck:fold',e);}
    b.setAttribute('aria-expanded',String(!workFolded));endBox.classList.toggle('folded',workFolded);
    if(holdEnd)return;
    hold();own=jumpScroll.scrollTop;holdEnd=gapOf(jumpScroll)<=NEAR;mark();syncJump();
  });
  return b;
}
function endNode(ctx,t){
  lastCtx=ctx;
  var bg=t&&t.background&&t.background.tasks&&t.background.tasks.length?t.background:null,compacting=!!(t&&t.compacting),retry=!!(ctx.working&&t&&t.api_retry);
  var parts=[],folds=!!bg&&!P.isDesktopDocked();
  if(ctx.working||compacting){
    if(bg&&bg.phase==='waiting_for_agents'&&!compacting&&!retry)parts.push('waiting_for_agents');
    else{parts.push('strip');if(bg)parts.push('alongside');}
  }else if(bg&&bg.phase==='turn_ended')parts.push('turn_ended');
  if(parts[0]!=='strip')stripClock=null;
  if(!parts.length){endKey='';return null;}
  if(!endBox)endBox=el('div','dw-end');
  var key=JSON.stringify([ctx.pane,ctx.agent,ctx.since||0,ctx.answeringSince||0,parts,bg&&bg.tasks,folds]);
  if(key!==endKey){
    endKey=key;endBox.textContent='';endBox._ticks=[];
    var head=folds?foldHead():null;endBox.classList.toggle('folded',folds&&workFolded);
    parts.forEach(function(k){if(k==='strip')(head||endBox).appendChild(workingStrip(ctx,t));else endBox.appendChild(bgStrip(ctx,bg,k,head));});
    clearInterval(endTimer);
    if(endBox._ticks.length)endTimer=setInterval(function(){if(!endBox.isConnected){clearInterval(endTimer);return;}if(!offScreen(endBox))endBox._ticks.forEach(function(f){f();});},1000);
  }else if(parts[0]==='strip'){var w=workingStrip(ctx,t);if(!endBox.contains(w))endBox.insertBefore(w,endBox.firstChild);}
  return endBox;
}
function elapsedLabel(since){var sec=Math.max(0,Math.round((Date.now()-since)/1000));return sec<60?sec+'s':Math.floor(sec/60)+'m '+(sec%60)+'s';}
// "1 个 agent、2 个 shell".
function countsLabel(tasks){
  var n={agent:0,shell:0,other:0};tasks.forEach(function(x){n[x.kind==='agent'||x.kind==='shell'?x.kind:'other']++;});
  var out=[];if(n.agent)out.push(F('{0} agent(s)',n.agent));if(n.shell)out.push(F('{0} shell(s)',n.shell));if(n.other)out.push(F('{0} task(s)',n.other));
  return out.join(D(', '));
}
var BG_SHOWN=5,BG_STEP=23,BG_MAX_DEPTH=4;
// `head`: the phone's heading that folds it (foldHead), with the working strip in it when there is one.
function bgStrip(ctx,bg,phase,head){
  var tasks=bg.tasks,agents=tasks.filter(function(x){return x.kind==='agent';}).length,box=el('div','dw-bg '+phase),hd=el('div','hd');
  var text=phase==='waiting_for_agents'?F('Waiting for {0} background agent(s) to finish',agents)+(tasks.length>agents?F(' ({0} more background task(s))',tasks.length-agents):'')
    :phase==='turn_ended'?F('{0} finished its turn; {1} still running in the background',ctx.agent,countsLabel(tasks)):F('{0} running in the background',countsLabel(tasks));
  hd.title=F(phase==='waiting_for_agents'?'{0} finished its own step and waits for the background agents before it goes on':phase==='turn_ended'?'When these tasks finish, {0} is told and may go on working':'{0} is working; these tasks run beside it in the background',ctx.agent);
  hd.appendChild(ic(phase==='turn_ended'?'checkmark.circle':'arrow.triangle.branch',10.5));hd.appendChild(el('span','lb',text));
  // What the folded line says in its place: the state, the time, how many run.
  if(head&&phase!=='alongside')hd.appendChild(el('span','st',D(phase==='turn_ended'?'Turn finished':'Waiting for agents')));
  if(phase==='waiting_for_agents'&&ctx.since){var tm=el('span','t',elapsedLabel(ctx.since));hd.appendChild(tm);endBox._ticks.push(function(){tm.textContent=elapsedLabel(ctx.since);});}
  if(head){
    var said=D('{0} in the background').split('{0}');
    hd.appendChild(el('span','dt','·'));hd.appendChild(el('span','wd',said[0]));hd.appendChild(el('span','num',String(tasks.length)));hd.appendChild(el('span','wd',said[1]));
    hd.appendChild(ic('chevron.down',9)).classList.add('cv');head.appendChild(hd);
  }
  box.appendChild(head||hd);
  tasks.slice(0,BG_SHOWN).forEach(function(task){
    var open=task.kind==='agent'&&!!task.log,depth=Math.min(Math.max(task.depth||0,0),BG_MAX_DEPTH),row=el(open?'button':'div','dw-bgr');
    if(open)row.type='button';
    row.style.paddingLeft=(21+Math.max(depth-1,0)*BG_STEP)+'px';
    if(depth>0)row.appendChild(el('span','br','└'));
    var g=ic(task.kind==='agent'?'sparkles':task.kind==='shell'?'terminal':'circle.dotted',9.5);if(task.kind==='agent')g.classList.add('ag');row.appendChild(g);
    var name=task.title||D('Background task');row.appendChild(el('span','nm',name));
    row.appendChild(el('span','kd',task.kind==='agent'?'subagent':task.kind==='shell'?'shell':D('task')));
    row.appendChild(el('span','sp'));
    if(open){row.appendChild(ic('chevron.right',9));row.setAttribute('aria-label',name+'，'+(task.depth>0?D('a subagent started by the subagent above'):'subagent'));
      row.addEventListener('click',function(){openSubagent(ctx,task.log,task.title);});}
    box.appendChild(row);
  });
  if(tasks.length>BG_SHOWN)box.appendChild(el('div','more',F('{0} more',tasks.length-BG_SHOWN)));
  return box;
}

// ── A subagent's whole conversation, read-only, over the window (DeckSubagentTranscriptView):
// its task, its steps drawn by the conversation's rows, re-read every 2 s while it runs. ──
var sheet=null;
function openSubagent(ctx,path,title){
  closeSubagent();
  var root=document.getElementById('deck');if(!root||!path)return;
  var st={path:path,title:title||'',pane:ctx.pane,read:null,taskOpen:false,timer:0,first:true};
  var wrap=el('div','dw-sheet'),card=el('div'),head=el('div','sh'),sc=el('div','sc'),col=el('div');
  wrap.addEventListener('mousedown',function(e){if(e.target===wrap)closeSubagent();});
  var tile=el('span','tile');tile.appendChild(ic('sparkles',13));head.appendChild(tile);
  var tt=el('div','tt'),tb=el('b'),ts=el('span');tt.appendChild(tb);tt.appendChild(ts);head.appendChild(tt);
  var pill=el('span','pill');head.appendChild(pill);
  var x=el('button','x');x.type='button';x.title=D('Close (Esc)');x.appendChild(ic('xmark',10.5));x.addEventListener('click',closeSubagent);head.appendChild(x);
  sc.appendChild(col);
  var down=el('button','down');down.type='button';down.setAttribute('aria-label',D('Go to the latest'));down.appendChild(ic('arrow.down',11));down.addEventListener('click',function(){sc.scrollTop=sc.scrollHeight;});
  card.appendChild(head);card.appendChild(sc);card.appendChild(down);wrap.appendChild(card);
  function key(e){if(e.key==='Escape'){e.preventDefault();e.stopPropagation();closeSubagent();}}
  document.addEventListener('keydown',key,true);
  st.close=function(){clearTimeout(st.timer);document.removeEventListener('keydown',key,true);wrap.remove();};
  st.draw=function(){
    var r=st.read||{},meta=r.meta||null,turns=r.turns||[],running=!!r.running;
    var name=trim(meta&&meta.description)||st.title||'Subagent';tb.textContent=name;
    ts.textContent=['Subagent'].concat(meta&&meta.agentType?[meta.agentType]:[]).concat(meta&&meta.model?[meta.model]:[]).join(' · ');
    pill.style.setProperty('--d-pc','var('+(running?'--d-accent':'--d-green')+')');pill.textContent='';pill.appendChild(el('i'));pill.appendChild(document.createTextNode(D(running?'Running':'Ended')));
    var task=turns[0]&&turns[0].kind==='user'?turns[0]:null,body=task?turns.slice(1):turns;
    col.textContent='';
    if(task){var tc=el('div','task'+(st.taskOpen?' open':'')),th=el('div');th.appendChild(el('span',null,D('Task')));
      if(task.text.length>320||(task.text.match(/\n/g)||[]).length>5){var tg=el('button',null,D(st.taskOpen?'Collapse':'Expand'));tg.type='button';tg.addEventListener('click',function(){st.taskOpen=!st.taskOpen;st.draw();});th.appendChild(tg);}
      tc.appendChild(th);tc.appendChild(el('p',null,task.text));col.appendChild(tc);}
    if(!st.read)col.appendChild(el('div','note',D('Reading…')));
    else if(!body.length)col.appendChild(el('div','note',D(running?'No steps recorded yet':'No steps recorded')));
    var sub={pane:st.pane,agent:name,onQuote:ctx.onQuote};
    body.forEach(function(turn){col.appendChild(turn.kind==='user'?el('div','msg',turn.text||''):turnNode(sub,turn,false));});
  };
  function load(){
    P.api('POST',{action:'deckTranscript',pane:st.pane,subagent:st.path,whole:true}).then(function(j){
      if(sheet!==st)return;var atEnd=sc.scrollHeight-sc.scrollTop-sc.clientHeight<40,same=JSON.stringify(j)===JSON.stringify(st.read);
      st.read=j;if(!same){st.draw();if(st.first||atEnd)sc.scrollTop=sc.scrollHeight;}st.first=false;
      if(j.running)st.timer=setTimeout(load,2000);
    }).catch(function(e){P.log('deck:subagent-sheet',e);if(sheet===st){st.read=st.read||{turns:[]};st.draw();}});
  }
  sheet=st;st.draw();root.appendChild(wrap);load();
}
function closeSubagent(){if(sheet){var s=sheet;sheet=null;s.close();}}

// A conversation with no log of its own and no turns read from the screen: the terminal's screen,
// live (DeckConversationView.emptyTerminalPreview). Null for an agent with a log (its new
// conversation is the chrome's fresh state).
function terminalPreview(t){
  if(!t||/^track_a/.test(t.source||'')||(t.turns&&t.turns.length))return null;
  var box=el('div','dw-tprev'),h=el('div');h.appendChild(ic('terminal',11.5));h.appendChild(el('span',null,D('No structured conversation yet; showing the terminal live')));box.appendChild(h);
  box.appendChild(el('pre',null,trim(t.viewport_tail)?String(t.viewport_tail).replace(/\s+$/,''):D('Waiting for output…')));
  return box;
}

// ── The goal (DeckGoalBannerView): its status in Deck's words, the objective, 继续目标 / dismiss ──
var GOAL={active:['target','Goal active','--d-accent'],paused:['pause.circle.fill','Goal paused','--d-amber'],complete:['checkmark.circle.fill','Goal complete','--d-green']},dismissed={},goalOpen={};
function goalCard(pane,g,actions){
  if(!g||(g.status==='complete'&&dismissed[pane]===g.objective))return null;
  var spec=GOAL[g.status]||GOAL.active,card=el('div','dw-goal'+(goalOpen[pane]?' open':'')),h=el('div','h');card.style.setProperty('--d-gc','var('+spec[2]+')');
  h.appendChild(ic(spec[0],11.5));h.appendChild(el('span',null,D(spec[1])));if(g.duration_label)h.appendChild(el('span','dur',g.duration_label));h.appendChild(el('span','sp'));
  if(g.status==='paused'&&actions&&actions.resume){var r=el('button','res',D('Resume goal'));r.type='button';r.addEventListener('click',function(e){e.stopPropagation();actions.resume();});h.appendChild(r);}
  var long=(g.objective||'').length>90;
  function toggle(){goalOpen[pane]=!goalOpen[pane];card.classList.toggle('open',!!goalOpen[pane]);if(cv){cv.replaceWith(cv=ic(goalOpen[pane]?'chevron.up':'chevron.down',10));}}
  var cv=null;if(long){var tb=el('button');tb.type='button';cv=ic(goalOpen[pane]?'chevron.up':'chevron.down',10);tb.appendChild(cv);tb.addEventListener('click',function(e){e.stopPropagation();toggle();});h.appendChild(tb);}
  if(g.status==='complete'){var x=el('button');x.type='button';x.title=D('Close');x.appendChild(ic('xmark',9.5));x.addEventListener('click',function(e){e.stopPropagation();dismissed[pane]=g.objective;card.remove();});h.appendChild(x);}
  card.appendChild(h);
  if(g.objective){var o=el('div','o',g.objective);if(long)o.addEventListener('click',toggle);card.appendChild(o);}
  return card;
}

G._wbDeckConv={closeViewer:function(){var open=!!document.getElementById('dw-viewer');if(closeViewer)closeViewer();return open;},markdown:markdown,rememberUpload:rememberUpload,handoffHead:HANDOFF_HEAD,handoffMark:HANDOFF_MARK,stats:stats,css:CSS,render:render,restorePlace:restorePlace,toEnd:toEnd,holdEnd:function(){holdEnd=true;if(jumpScroll)own=jumpScroll.scrollTop;},following:following,mark:mark,hold:hold,above:above,quiet:function(ms){quietUntil=Date.now()+ms;},early:early,wholeTurns:wholeTurns,moving:moving,settled:function(fn){held.settled(fn);},leaving:leaving,hand:hand,place:place,gap:function(){return jumpScroll?gapOf(jumpScroll):0;},terminalPreview:terminalPreview,carry:carry,carried:carriedOf,fetch:fetch,loadEarlier:loadEarlier,userRow:userRow,markdown:markdown,goalCard:goalCard,copyButton:copyButton,D:D,F:F,
  // For tests: the turns as [kind, text], and what each tool row shows.
  rows:function(t){return t?t.turns.map(function(x){return [x.kind,x.text];}):null;},
  tools:function(t){var out=[];(t?t.turns:[]).forEach(function(x){resolved(x).forEach(function(s){if(s.kind==='tool'&&s.tool)out.push({name:toolName(s.tool.name||''),detail:s.tool.detail,exit:s.tool.exitCode,ms:s.tool.durationMs,summary:s.tool.resultSummary||null,
    output:s.tool.output||null,changes:(s.tool.fileChanges||[]).map(function(c){return [c.path,c.additions,c.deletions];}),todos:(s.tool.todos||[]).length,sub:!!s.tool.subagentLog});});});return out;},
  highlight:function(code,lang){var p=el('pre');highlight(code,lang,p);return Array.prototype.map.call(p.childNodes,function(n){return [n.className||'',n.textContent];});},
  blocks:blocks};
})();

// ── Deck mode: the view of the tabs Fugue Agents has, over the page (DeckSidebarView, DeckConversationView,
// DeckWorkLogView, DeckMarkdownView, DeckGoalBannerView, DeckComposerView). index.html's switch at
// the top left (_wbMode) shows it; the conversation is the server's block.transcript for the tab's
// agent (nav deckTranscript), a prompt is typed into its terminal as Deck types one (deckSend). ──
(function(){
// (DeckPalette.light / .dark, the --d- variables, are index.html's: Terminal mode's list on a phone has them too.)
var DECK_CSS=[
'#deck{position:fixed;inset:0;z-index:30;display:flex;background:var(--d-canvas);color:var(--d-fg);font:13px/1.4 var(--d-font);-webkit-font-smoothing:antialiased}',
'#deck[hidden]{display:none}',
'body.deck-mode #mode-switch{background:rgba(var(--d-fg-rgb,17,19,24),.06)}',
'#deck button{cursor:default}:where(#deck button){font:inherit}',
// The sidebar: the terminal's tab rows (DeckSidebarGeometry).
'.dw-side{flex:0 0 248px;display:flex;flex-direction:column;min-width:0;background:var(--d-side);border-right:1px solid var(--d-border)}',
'.dw-band{flex:0 0 49px}',
'.dw-list{flex:1;overflow-y:auto;padding:0 0 10px;scrollbar-width:none}.dw-list::-webkit-scrollbar{display:none}',
'.dw-host{display:flex;align-items:center;gap:5px;height:24px;padding:0 12px 0 20px;color:var(--d-fg2);font:600 11px/1 var(--d-font)}',
'.dw-host+.dw-group,.dw-group+.dw-group{margin-top:6px}.dw-group+.dw-host{margin-top:10px}',
'.dw-ghead{height:26px;padding:1.5px 12px 0 22px;color:rgba(var(--d-fg-rgb),.5);font:500 11px/14px var(--d-font);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.dw-row{position:relative;display:flex;color:var(--d-fg);align-items:center;gap:7px;width:calc(100% - 18px);height:32px;margin:0 9px;padding:0 10px 0 11px;border:0;border-radius:16px;background:none;text-align:left}',
'.dw-row:hover{background:rgba(var(--d-fg-rgb),.04)}.dw-row.sel{background:var(--d-sel)}',
'.dw-tile{position:relative;flex:0 0 20px;width:20px;height:20px}.dw-tile img{position:absolute;left:1px;top:1px;width:18px;height:18px}',
'.dw-unseen{position:absolute;left:14px;top:-1px;width:7px;height:7px;border-radius:50%;background:var(--d-green);box-shadow:0 0 0 1.5px var(--d-side)}',
'.dw-unseen.blocked{background:var(--d-amber)}.dw-unseen.error{background:var(--d-red)}',
'.dw-cap{flex:1 1 auto;min-width:0;overflow:hidden;white-space:nowrap;font:400 13px/16px var(--d-font);opacity:.7;-webkit-mask-image:linear-gradient(to left,transparent,#000 6px);mask-image:linear-gradient(to left,transparent,#000 6px)}',
'.dw-row.sel .dw-cap{opacity:1}.dw-cap i{font-style:normal;color:rgba(var(--d-fg-rgb),.6)}',
'.dw-todo{flex:0 0 auto;font:500 10.5px/1 var(--d-font);color:var(--d-fg3)}',
'.dw-dots{display:inline-flex;gap:2.5px;align-items:center;flex:0 0 auto}.dw-dots i{width:3.5px;height:3.5px;border-radius:50%;background:currentColor;opacity:.25;animation:dw-dot 1.2s infinite}',
'.dw-dots i:nth-child(2){animation-delay:.2s}.dw-dots i:nth-child(3){animation-delay:.4s}@keyframes dw-dot{30%{opacity:.9}60%,100%{opacity:.25}}',
'.dw-none{padding:6px 22px;color:var(--d-fg3);font-size:11.5px}',
// The conversation column: a header as the pane header, the turns, the composer.
'.dw-main{flex:1;display:flex;flex-direction:column;min-width:0;position:relative}',
'.dw-head{flex:0 0 44px;display:flex;align-items:center;gap:7px;padding:7px 12px 0 10px;min-width:0}',
'.dw-head img{width:16px;height:16px;flex:0 0 16px}.dw-head .t{font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;max-width:60%}',
'.dw-head .p{font-size:11px;color:rgba(var(--d-fg-rgb),.6);white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex:1;min-width:0}',
'.dw-state{flex:0 0 auto;display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:10px;background:var(--d-pill);color:var(--d-fg2);font:500 11px/16px var(--d-font)}',
'.dw-state.working{color:var(--d-accent);background:var(--d-accent-soft)}.dw-state.waiting_for_user{color:var(--d-amber)}.dw-state.error{color:var(--d-red)}.dw-state.done{color:var(--d-green)}',
// The conversation scrolls from its end ("The view of the conversation" above); a short one starts at the top.
'.dw-scroll{flex:1;display:flex;flex-direction:column-reverse;overflow-y:auto;overflow-x:hidden;min-height:0}',
'.dw-col{flex:0 0 auto;display:flex;flex-direction:column;min-width:0;margin-bottom:auto}',
'.dw-empty{margin:84px auto 0;max-width:420px;text-align:center;color:var(--d-fg2)}.dw-empty b{display:block;margin-bottom:6px;color:var(--d-fg);font:600 16px/1.3 var(--d-font)}.dw-empty span{font-size:12.5px;line-height:1.5}',
// The composer's column: goal, cards that ask, the composer card (DeckComposerView).
'.dw-cards{display:flex;flex-direction:column;gap:8px}.dw-cards:empty{display:none}',
'.dw-foot{flex:0 0 auto;display:flex;flex-direction:column;gap:8px;padding:0 20px 10px;background:var(--d-canvas);position:relative}',
'.dw-foot::before{content:"";position:absolute;left:0;right:0;top:-12px;height:12px;background:linear-gradient(to bottom,transparent,var(--d-canvas));pointer-events:none}',
'.dw-ask{padding:10px 12px;border:1px solid var(--d-border);border-radius:10px;background:var(--d-card);font-size:12.5px;line-height:1.45}',
'.dw-ask .m{white-space:pre-wrap;margin-bottom:8px}.dw-ask .b{display:flex;flex-wrap:wrap;gap:6px}',
'.dw-ask button{padding:5px 10px;border:1px solid var(--d-border);border-radius:7px;background:var(--d-raised);color:var(--d-fg);font:500 12px/1 var(--d-font)}',
'.dw-ask button.primary{background:var(--d-pbg);color:var(--d-pfg);border-color:transparent}.dw-ask button.danger{color:var(--d-red)}',
'.dw-comp{border:1px solid var(--d-border);border-radius:16px;background:var(--d-comp);box-shadow:var(--d-shadow)}',
'.dw-comp textarea{display:block;box-sizing:border-box;width:100%;min-height:42px;max-height:220px;margin:0;padding:12px 16px 4px;border:0;outline:0;resize:none;background:none;color:var(--d-fg);font:13.5px/1.5 var(--d-font)}',
'.dw-comp textarea::placeholder{color:var(--d-fg3)}',
'.dw-bar{display:flex;align-items:center;gap:8px;height:40px;padding:0 8px 0 12px}',
'.dw-agent{display:inline-flex;align-items:center;gap:6px;min-width:0;color:var(--d-fg2);font:500 12px/1 var(--d-font)}.dw-agent img{width:16px;height:16px}',
'.dw-send{margin-left:auto;display:inline-flex;align-items:center;justify-content:center;width:28px;height:28px;border:0;border-radius:50%;background:var(--d-pbg);color:var(--d-pfg)}',
'.dw-send:disabled{opacity:.3}.dw-send svg{width:12px;height:12px}',
'.dw-strip{display:flex;align-items:center;gap:6px;padding:0 6px;min-height:18px;color:var(--d-fg3);font-size:11px}',
'.dw-strip .e{color:var(--d-red)}'
].join('\n');
var GLYPH={
  brain:'<path d="M5 2.2a2 2 0 0 0-3 1.6 2 2 0 0 0-.6 3.3A2 2 0 0 0 4 9.8a1.8 1.8 0 0 0 2 .5V2.6A1.8 1.8 0 0 0 5 2.2zM7 2.2a2 2 0 0 1 3 1.6 2 2 0 0 1 .6 3.3A2 2 0 0 1 8 9.8a1.8 1.8 0 0 1-2 .5"/>',
  terminal:'<rect x="1" y="2" width="10" height="8" rx="1.6"/><path d="M3.3 4.6l1.6 1.4-1.6 1.4M6.2 7.6h2.4"/>',
  doc:'<path d="M3 1.2h4l2.4 2.4v7.2H3z"/><path d="M4.6 5.6h3M4.6 7.6h3"/>',
  clip:'<path d="M9.8 5.6 6.2 9.2a2.5 2.5 0 0 1-3.5-3.5l3.9-3.9a1.6 1.6 0 0 1 2.3 2.3L5.1 7.9a.8.8 0 0 1-1.1-1.1l3.4-3.4"/>',
  docplus:'<path d="M3 1.2h4l2.4 2.4v7.2H3z"/><path d="M6.2 5v3.6M4.4 6.8H8"/>',
  pencil:'<path d="M8.4 1.6l2 2-6.2 6.2-2.6.6.6-2.6z"/>',
  search:'<circle cx="5" cy="5" r="3.4"/><path d="M7.6 7.6l3 3"/>',
  globe:'<circle cx="6" cy="6" r="4.8"/><path d="M1.2 6h9.6M6 1.2c1.6 1.4 1.6 8.2 0 9.6M6 1.2c-1.6 1.4-1.6 8.2 0 9.6"/>',
  sparkles:'<path d="M5 1.5l.9 2.6 2.6.9-2.6.9L5 8.5l-.9-2.6L1.5 5l2.6-.9zM9 7l.5 1.5L11 9l-1.5.5L9 11l-.5-1.5L7 9l1.5-.5z"/>',
  checklist:'<path d="M1.5 3l1 1 1.6-1.8M1.5 7.4l1 1 1.6-1.8M5.8 3.4h4.7M5.8 7.8h4.7"/>',
  wrench:'<path d="M7.6 1.4a2.6 2.6 0 0 0-2.4 3.5L1.6 8.5a1.1 1.1 0 0 0 1.6 1.6L6.8 6.6a2.6 2.6 0 0 0 3.5-2.4L8.9 5.6 7.4 5.1 6.9 3.6z"/>',
  puzzle:'<path d="M2 4h2a1.2 1.2 0 1 1 2.4 0h2v2a1.2 1.2 0 1 1 0 2.4v2H2z"/>',
  clock:'<circle cx="6" cy="6" r="4.6"/><path d="M6 3.4V6l1.8 1.2"/>',
  qcircle:'<circle cx="6" cy="6" r="4.8"/><path d="M4.8 4.8a1.2 1.2 0 1 1 1.7 1.1c-.4.2-.5.5-.5.9"/><circle class="f" cx="6" cy="8.4" r=".5"/>',
  question:'<path d="M2 2h8v6H5.5L3 10V8H2z"/><path d="M5 4.2a1 1 0 1 1 1.4.9c-.4.2-.4.5-.4.9"/>',
  target:'<circle cx="6" cy="6" r="4.6"/><circle cx="6" cy="6" r="2.2"/><circle class="f" cx="6" cy="6" r=".8"/>',
  pause:'<circle cx="6" cy="6" r="4.6"/><path d="M4.9 4.3v3.4M7.1 4.3v3.4"/>',
  check:'<circle cx="6" cy="6" r="4.6"/><path d="M4 6.1l1.4 1.4L8.1 4.7"/>',
  copy:'<rect x="4" y="4" width="6.4" height="6.4" rx="1.2"/><path d="M8 4V2.8A1.2 1.2 0 0 0 6.8 1.6H2.8A1.2 1.2 0 0 0 1.6 2.8v4A1.2 1.2 0 0 0 2.8 8H4"/>',
  tick:'<path d="M2.4 6.3l2.4 2.4 4.8-5"/>',
  warn:'<path d="M6 1.4l5 8.8H1z"/><path d="M6 4.8v2.4"/><circle class="f" cx="6" cy="8.6" r=".5"/>',
  right:'<path d="M4.4 2.6L7.8 6 4.4 9.4"/>',down:'<path d="M2.6 4.4L6 7.8l3.4-3.4"/>',
  more:'<circle cx="6" cy="6" r="4.6"/><circle class="f" cx="4" cy="6" r=".6"/><circle class="f" cx="6" cy="6" r=".6"/><circle class="f" cx="8" cy="6" r=".6"/>',
  up:'<path d="M6 10.4V1.8M2.6 5.2L6 1.8l3.4 3.4"/>',stop:'<rect class="f" x="1.5" y="1.5" width="9" height="9" rx="2"/>'
};
function svg(name,size){var s=size||11;var w=document.createElement('span');w.innerHTML='<svg width="'+s+'" height="'+s+'" viewBox="0 0 12 12" aria-hidden="true">'+GLYPH[name]+'</svg>';return w.firstChild;}

var root=null,listEl,sideHand,headEl,scrollEl,colEl,footEl,cardsEl,compEl,ta,sendBtn,agentEl,stripEl;
var on=false,cur=null,treeSeen=null,timer=0,seq=0,lastSideKey='',lastConvKey='',late=false;
// Per pane: the transcript shown ({t, raw, hash, err}: C.fetch), prompts sent and not yet in it, the draft.
var store={},pend={},drafts={};
function S(pane){return store[pane]||(store[pane]={t:null,hash:'',err:''});}
var AGENT_ICONS={claude:1,codex:1,traex:1,agy:1,'cursor-agent':1,gemini:1,grok:1};
var AGENT_NAMES={claude:'Claude Code',codex:'Codex',traex:'TRAE',agy:'Antigravity','cursor-agent':'Cursor',gemini:'Gemini',grok:'Grok'};
function agentName(t,th){var n=th&&AGENT_NAMES[th.p.icon];return t&&t.agent_name&&(!n||/^(Claude Code|Codex|TRAE|Antigravity|Cursor)$/.test(t.agent_name))?t.agent_name:n||(t&&t.agent_name)||(th&&th.p.title)||'';}
// Whether the server of session `s` names its panes' agents itself (agent_meta.v1): the tree says
// so for this machine's and each remote host's record for its own (`names_agents`). Then `agent`
// is the answer, as in Deck (DeckBlockSnapshot.detectedAgentName): an agent's program that has
// not opened its terminal UI (`codex update`, `claude --version`) is no conversation. Only the
// panes of a server that does not say are told by their program's glyph.
function namesAgents(t,s){
  if(!s.host)return !!t.names_agents;
  return (t.hosts||[]).some(function(h){return h.id===s.host&&h.names_agents;});
}
function isAgentPane(p,named){return typeof p.exited!=='number'&&(!!p.agent||(!named&&!!AGENT_ICONS[p.icon]));}

// The threads: each tab with a coding agent running (DeckSessionSnapshot.filteredForAgents), at
// its focused agent pane, by host and session.
function threads(t){
  var out=[];if(!t||!t.sessions)return out;
  t.sessions.forEach(function(s){var named=namesAgents(t,s);s.tabs.forEach(function(tab){
    var agents=tab.panes.filter(function(x){return isAgentPane(x,named);});if(!agents.length)return;
    var p=agents.filter(function(x){return x.id===tab.focused;})[0]||agents[0];
    // Deck's name for the row (DeckWindowSnapshot.displayLabel): the tab's own name, else the
    // agent pane's as Deck names it (the program's title as it is, not Fugue's product name).
    out.push({s:s,tab:tab,p:p,title:(tab.labelled&&tab.title)||p.deckTitle||tab.title||p.title||''});
  });});
  return out;
}
function threadOf(pane){var all=threads(P.tree());for(var i=0;i<all.length;i++){if(all[i].p.id===pane||all[i].tab.panes.some(function(x){return x.id===pane;}))return all[i];}return null;}
function dirName(path){var p=String(path||'').replace(/\/+$/,'');var i=p.lastIndexOf('/');return i>=0?p.slice(i+1):p;}
function shortPath(path){var h=(P.tree()||{}).home;var p=String(path||'');if(h&&p.indexOf(h)===0)p='~'+p.slice(h.length);return p;}
function activityOf(th){var p=th&&th.p;if(!p)return'idle';return p.activity==='blocked'?'waiting_for_user':p.activity==='working'?'working':p.activity==='error'?'error':p.activity==='done'?'done':'idle';}

// The conversation itself (turns, work log, Markdown, goal): "Deck mode: conversation" above.
var C=G._wbDeckConv;
// Deck mode's words, as the conversation's (C.D): Deck's Chinese on a Chinese page, else English.
function T(s){return G._wbDeckConv.D(s);}
function fmt(s,n){return T(s).replace('{0}',n);}
function userRow(text,note,noteClass,actions){return C.userRow(text,{pane:cur,note:note,noteClass:noteClass,actions:actions});}

// ── The conversation: the turns read, then the prompts sent that the agent has not logged yet ──
function userTexts(t,from){
  var turns=t&&t.turns||[],at=from?turns.findIndex(function(x){return x.id===from;}):-1;
  return turns.slice(Math.max(0,at)).filter(function(x){return x.kind==='user'&&!/^deck-queued-/.test(x.id);}).map(function(x){return String(x.text||'');});
}
function norm(s){return String(s||'').replace(/\s+/g,'');}
// The user turns that are this prompt, or hold it as lines of their own: Claude Code and Antigravity
// make one turn of the prompts that waited (queue_after_interrupt::user_turns_with).
function asSent(text,t,from){
  var want=norm(text);
  return userTexts(t,from).filter(function(x){
    if(!want)return false;if(norm(x)===want)return true;
    var rows=x.split('\n').map(norm);
    for(var i=0;i<rows.length;i++)for(var j=i,rest=want;rows[i]&&j<rows.length&&rest.indexOf(rows[j])===0;j++){rest=rest.slice(rows[j].length);if(!rest)return true;}
    return false;
  }).length;
}
// A prompt is delivered once the log has one more user turn with its text than when it was sent;
// earlier records read since (above `from`) do not count.
function settlePending(pane){
  var list=pend[pane];if(!list||!list.length)return;
  pend[pane]=list.filter(function(p){return !p.sent||(p.launch?!userTexts(S(pane).t).length:asSent(p.text,S(pane).t,p.from)<=p.before)&&Date.now()-p.at<600000;});
}
// When the answer the agent works on began; an older server only says when it went to work, which
// with nothing but background work left is long before a prompt just sent.
function answeringSince(th){var p=th&&th.p;return p&&(p.answeringSince||p.activity==='working'&&!p.backgroundOnly&&p.since)||0;}
// A conversation started here whose agent has not logged its first prompt yet: the prompt shows as
// sent and the agent as working from the send on (Deck's showOutgoingPrompt), first over the draft,
// then over its tab, whose conversation is empty or not read yet. Not for longer than a start takes:
// an agent that asks to sign in first is not working.
function startingAt(pane){var p=(pend[pane]||[]).filter(function(x){return x.launch;})[0];return p&&(pendingTab(pane)||Date.now()-p.at<90000)?p.at:0;}
function renderConv(toEnd){
  if(!root)return;if(convHidden()){footEl._k=null;return;}
  var s=cur?S(cur):null,th=threadOf(cur),t=s&&s.t,a=t?t.activity:activityOf(th),agent=agentName(t,th),d=pendingTab(cur),began=cur?startingAt(cur):0;
  if(began){if(!t&&!s.err){t={turns:[],activity:'working'};s={t:t,hash:'',err:''};}if(d)agent=agentTitle(d.agent,d.host);if(a==='idle'||a==='done')a='working';}
  var key=JSON.stringify([cur,s&&s.hash,s&&s.err,a,pend[cur]||[],s&&s.loadingEarlier,t&&t.turns.length,t&&t.earlier_offset,!!th,answeringSince(th),began]);
  try{renderFoot(began&&!S(cur).t?null:t,a,agent,th);}catch(e){P.log('deck:foot',e);}
  if(key===lastConvKey)return;
  // The reader is scrolling it: drawn once the view has come to rest, but for the turns above it.
  if(!toEnd&&drawnPane===cur&&C.moving()){C.above(colEl,cur);C.settled(drawRest);return;}
  // The key counts as drawn only once it is: a drawing that threw used to keep its key, so the
  // conversation was never drawn again until it changed, and the spinner stayed.
  try{drawConv(toEnd,s,th,t,a,agent);lastConvKey=key;drawnPane=cur;}
  catch(e){
    lastConvKey='';drawnPane=null;P.log('deck:render',e);
    colEl.textContent='';colEl.appendChild(el('div','dw-empty',T('Could not show the conversation')+' ('+G._wbWhy(e)+')'));
  }
}
var drawnPane=null,pendRows=new WeakMap();
function drawRest(){if(on)renderConv();}
function drawConv(toEnd,s,th,t,a,agent){
  if(drawnPane!==cur){C.leaving(colEl);drawnPane=null;}
  var keep=!toEnd&&!!s&&!C.following(cur);if(keep)C.mark();
  if(!cur||!th&&!t){colEl.textContent='';var e=el('div','dw-empty');e.appendChild(el('b',null,T('No agents running')));e.appendChild(el('span',null,T('Start a coding agent in Terminal mode; its conversation shows here.')));colEl.appendChild(e);return;}
  if(!t){colEl.textContent='';colEl.appendChild(s.err?el('div','dw-empty',T('Could not read the conversation')+' ('+s.err+')'):stateNode('loading'));return;}
  // The prompts sent and not yet logged, with Edit / Send Now under queued ones; a conversation
  // with no turns shows Deck's fresh state.
  var tail=(pend[cur]||[]).map(function(p){
    var left=leftByInterrupt(p,t,a),note=left?fmt('{0} was interrupted; this message has not been sent',agent):fmt('Queued: {0} takes it after the current step',agent);
    // The same row while nothing in it changes: a click on its buttons lands on what was pressed.
    var k=JSON.stringify([p.text,!!p.queued,note]),had=pendRows.get(p);if(had&&had.k===k)return had.n;
    var n=userRow(p.text,p.queued?note:'','',p.queued?[queuedActions(p.text,p,left)]:undefined);pendRows.set(p,{k:k,n:n});return n;});
  if(!t.turns.length&&!tail.length&&!C.carried(cur).length)tail.push(C.terminalPreview(t)||stateNode('fresh',th,t));
  // The server counts an agent as working while shells it left behind run on after its turn; the
  // agent itself is not: no "思考中", and its last turn is drawn as ended. With a prompt sent and not
  // in its log yet it is taking that up, as the composer has it.
  var left=!!t.background&&t.background.phase==='turn_ended'&&restsOnBackground(cur);
  C.render(colEl,s,{pane:cur,agent:agent,working:a==='working'&&!left,since:th&&th.p.since||startingAt(cur),answeringSince:answeringSince(th)||startingAt(cur),tail:tail,redraw:function(){lastConvKey='';renderConv();},
    queuedActions:function(text){return [queuedActions(text,null)];},onQuote:quoteReply});
  // A conversation opened on a phone shows its latest at once (the user's choice, 2026-12-21); the
  // desktop page comes back to where its reader left it (Deck's bookmarks).
  if(keep)C.hold();else if(!C.restorePlace(scrollEl,cur,ui.phone))C.toEnd(scrollEl);
}
// The conversation is on screen in a window in front: what the tab reported is seen (Deck's
// markShownRepliesSeen), for every client.
function markSeen(pane){
  var th=threadOf(pane),s=S(pane);if(ui.phone&&ph.screen!=='thread')return;if(!th||!th.p.unseen||document.visibilityState==='hidden'||!document.hasFocus())return;
  if(s.seenAt&&Date.now()-s.seenAt<3000)return;s.seenAt=Date.now();
  P.api('POST',{action:'deckSeen',pane:pane}).catch(function(e){P.log('deck:seen',e);});
}

// ── Reading: the selected tab's conversation, often while its agent works ──
function fetchNow(){clearTimeout(timer);timer=0;tick();}
// A phone showing the list: the conversation it left is off screen. Its agent may keep working,
// with a conversation of a megabyte or more whose working turn changes every second: reading it,
// drawing that turn again and its card and composer under it while the list shows took the
// phone's main thread from the list (user report 2026-12-19, build 853). Nothing of it is read or
// drawn then; opening it draws what was kept at once and reads on from its hash.
function convHidden(){return ui.phone&&ph.screen==='list';}
// One read of a conversation at a time. A read that has not answered in STALL_MS (a request lost on
// the way: a phone that switched networks, a relay tunnel that reconnected; fetch has no timeout of
// its own) no longer holds the next one back: it used to, for good, and the thread stayed on "Syncing
// the thread's context…". One read `ahead` is of little and holds an opened one back for less.
var STALL_MS=15000,AHEAD_MS=1500;
function fetchT(pane,ahead,then){
  var s=S(pane),now=Date.now();
  if(s.reading&&now-s.reading<(s.ahead&&!ahead?AHEAD_MS:STALL_MS))return;
  s.reading=now;s.ahead=!!ahead;
  C.fetch(pane,s,function(changed){
    s.reading=0;if(then)then();
    try{settlePending(pane);}catch(e){P.log('deck:settle',e);}
    // Not on screen: drawn when it is opened, which reads it again if this failed.
    if(pane!==cur||!on||convHidden()){if(!s.t)s.err='';return;}
    // Its last turns came first: the rest of it is on its way while they are drawn.
    if(changed&&!s.err&&s.t&&s.t.partial)fetchT(pane);
    try{renderHead();}catch(e){P.log('deck:head',e);}renderConv();markSeen(pane);
  },ahead);
}
// ── Reading ahead: the last turns of the conversations likely to be opened next ──
// Those with something the reader has not seen or that wait for them, then those that changed last;
// again when their state changes, and every half minute while the agent works. One at a time, never
// while the list is scrolled, and nothing is drawn: a phone's list stays smooth. Only of this
// computer's tabs, since another host sends each conversation whole to this server.
var AHEAD=8,aheadAt=0;
function readAhead(){
  if(!on||document.visibilityState==='hidden'||(navigator.connection||{}).saveData||sideHand.moving()||C.moving()||Date.now()-aheadAt<STALL_MS)return;
  function calls(p){return p.unseen||p.activity==='blocked'?1:0;}
  var now=Date.now(),next=threads(P.tree()).map(function(x){return x.s.host?null:x.p;}).filter(function(p){return p&&(p.id!==cur||convHidden());})
    .sort(function(a,b){return calls(b)-calls(a)||(b.since||0)-(a.since||0);}).slice(0,AHEAD)
    .filter(function(p){var s=S(p.id);return !s.reading&&(s.readFor!==aheadKey(p)||p.working&&now-s.readAt>30000);})[0];
  if(!next)return;
  var s=S(next.id);s.readFor=aheadKey(next);s.readAt=aheadAt=now;
  fetchT(next.id,true,function(){aheadAt=0;setTimeout(readAhead,100);});
}
function aheadKey(p){return [p.activity,p.since,!!p.unseen].join();}
function busy(){var a=activityOf(threadOf(cur));return a==='working'||(pend[cur]||[]).length>0;}
// Its own turn over and only background work left (Claude Code waiting for its subagents, or a
// turn ended with a shell still running): the server's working.sub (the row's backgroundOnly),
// or the conversation's background phase. Claude Code's input box takes a prompt or a command at
// once then (DeckStore.ownTurnRestsOnBackgroundWork). A prompt of the page's sent and not in the
// log yet is the agent taking it up; one held for a model switch is not on its way.
function restsOnBackground(pane){
  var th=threadOf(pane),t=pane&&S(pane).t,bg=t&&t.background;
  if(!(th&&th.p.backgroundOnly)&&!(bg&&bg.phase&&bg.phase!=='alongside'))return false;
  return (pend[pane]||[]).every(function(p){return p.held;});
}
// What the composer and a typed command go by: the activity `a`, with an agent resting on
// background work taking input as an idle one does (DeckStore.activeComposerActivity).
function inputActivity(pane,a){
  if(a===undefined)a=(pane&&S(pane).t&&S(pane).t.activity)||activityOf(threadOf(pane));
  return a==='working'&&restsOnBackground(pane)?'idle':a;
}
// Each step on its own, and the next tick always: one that threw (a row or header drawn from an
// odd tree) ended the polling for good, and a thread selected then was never read.
function tick(){
  timer=0;if(!on)return;
  try{
    var t=P.tree();
    if(t!==treeSeen){treeSeen=t;
      // The tab shown closed: the first thread, as Deck selects after a close.
      if(cur&&t&&!P.locateId(cur)&&!pendingTab(cur)){cur=null;if(ui.phone)phShow('list');}
      // No tab shown: the first thread; for a page that opened with none (`late`), the tab on
      // screen if an agent runs in it, as setMode chooses.
      renderSide();renderHead();if(!cur){var first=(late&&threadOf(P.focusedPaneId()))||threads(t)[0];if(first){late=false;select(first.p.id);}else renderBody();}
    }
  }catch(e){P.log('deck:tree',e);}
  try{tick0();}catch(e){P.log('deck:tick',e);}
  try{if(cur&&!pendingTab(cur)&&document.visibilityState!=='hidden'&&!convHidden())fetchT(cur);}catch(e){P.log('deck:read',e);}
  try{readAhead();}catch(e){P.log('deck:ahead',e);}
  var quick=false;try{quick=busy();}catch(e){}
  timer=setTimeout(tick,quick?1000:2500);
}

// ── Deck mode: chrome/composer/sidebar (DeckSidebarView, DeckSidebarMenus, DeckSidebarActivity,
// DeckThreadHeaderView, DeckWindowChrome, DeckDraftHeroView, DeckComposerView, DeckCommandPaletteView,
// DeckClaudeQuestionCard, DeckLinkMenu, DeckInspectorView). Everything around the conversation. ──
var UI_CSS=[
// Chrome: the sidebar toggle right of the mode switch (DeckWindowChrome: x 91.75, 30 × 26).
'.dw-chrome{position:absolute;z-index:3;top:12px;left:80px;width:30px;height:26px}',
'.dw-ibtn{display:inline-flex;align-items:center;justify-content:center;position:relative;width:30px;height:30px;padding:0;border:0;background:none;color:rgba(var(--d-fg-rgb),.7)}',
'.dw-ibtn::before{content:"";position:absolute;left:50%;top:50%;width:28px;height:28px;margin:-14px 0 0 -14px;border-radius:50%;background:transparent}',
'.dw-ibtn:hover{color:var(--d-fg)}.dw-ibtn:hover::before{background:rgba(var(--d-fg-rgb),.075)}.dw-ibtn.on::before{background:rgba(var(--d-fg-rgb),.12)}',
'.dw-ibtn svg{position:relative}.dw-chrome .dw-ibtn{height:26px}',
'.dw-ibtn .dw-udot{position:absolute;left:calc(50% + 3px);top:calc(50% - 9px);width:7px;height:7px}',
'#deck.noside .dw-side,#deck.noside .dw-rsz{display:none}#deck.noside .dw-head{padding-left:134px}',
// The sidebar (DeckSidebarGeometry): canvas, 264 wide, the band's buttons at its right.
'.dw-side{flex:0 0 auto;width:var(--d-sw,264px);background:var(--d-canvas);border-right:0;position:relative}',
'.dw-rsz{position:absolute;top:0;bottom:0;left:calc(var(--d-sw,264px) - 3px);width:6px;z-index:2;cursor:col-resize;touch-action:none}',
'.dw-shield{position:fixed;inset:0;z-index:60;cursor:col-resize}',
'.dw-rsz::after{content:"";position:absolute;top:0;bottom:0;left:2.5px;width:1px;background:var(--d-border)}.dw-rsz:hover::after,.dw-rsz.drag::after{left:2px;width:2px;background:color-mix(in srgb,var(--d-accent) 45%,transparent)}',
'.dw-band{position:relative;flex:0 0 49px}.dw-band .dw-ibtn{position:absolute;top:10px}',
// Each glyph's ink centred where Deck draws it (measured against Deck's render): the eye half a
// point up, the command glyph half a point down.
'.dw-band .dw-ibtn:nth-child(3) svg{transform:translateY(-.5px)}.dw-band .dw-ibtn:nth-child(2) svg{transform:translateY(.5px)}',
'.dw-list{padding:0 0 12px}',
'.dw-sec+.dw-sec{margin-top:10px}.dw-pins{margin-bottom:10px}',
'.dw-host{display:flex;align-items:center;gap:5px;height:24px;padding:0 8px 0 12px;color:rgba(var(--d-fg-rgb),.72);font:600 11px/1 var(--d-font)}',
'.dw-host .hi{display:inline-flex;justify-content:center;width:13px;color:var(--d-fg2)}.dw-host.connecting .hi{color:var(--d-amber)}.dw-host.offline .hi{color:color-mix(in srgb,var(--d-red) 80%,transparent)}',
'.dw-host .hn{flex:0 1 auto;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dw-host .hc{color:var(--d-fg3);opacity:0}.dw-host:hover .hc,.dw-host.closed .hc{opacity:1}',
'.dw-host .hm{margin-left:auto;width:22px;height:22px;opacity:0}.dw-host:hover .hm,.dw-host.offline .hm{opacity:1}',
'.dw-hostoff{padding:6px 22px;color:var(--d-fg3);font-size:11px;line-height:1.35}.dw-hostoff button{display:block;margin-top:6px;padding:4px 9px;border:1px solid var(--d-border);border-radius:6px;background:var(--d-pill);color:var(--d-fg);font:500 11px/1.2 var(--d-font)}',
'.dw-group+.dw-group{margin-top:6px}',
// A session header as DeckFolderGroupHeader lays it out: 26 high, its 25 pt row drawn 2 pt up
// (an offset: what follows starts 26 below, as in Deck).
// Deck's first session starts right under its host's header (the base sheet put 6 px between).
'.dw-host+.dw-group{margin-top:0}',
'.dw-ghead{display:flex;align-items:center;gap:2px;height:25px;margin-bottom:1px;position:relative;top:-2px;padding:0 8px 0 22px;color:rgba(var(--d-fg-rgb),.5);font:500 11px/14px var(--d-font)}',
'.dw-ghead .gn{flex:1 1 auto;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.dw-ghead .gb{display:inline-flex;align-items:center;justify-content:center;width:22px;height:22px;padding:0;border:0;background:none;color:rgba(var(--d-fg-rgb),.5);opacity:0}',
'.dw-ghead:hover .gb{opacity:1}.dw-ghead .gb:hover{color:var(--d-fg)}.dw-ghead.closed .gb.chev{opacity:1}.dw-ghead .chev svg{transform:rotate(90deg);transition:transform .15s}.dw-ghead.closed .chev svg{transform:none}',
'.dw-pinhead{display:flex;align-items:center;gap:5px;height:26px;padding-left:22px;color:rgba(var(--d-fg-rgb),.5);font:500 11px/1 var(--d-font)}.dw-pinhead svg{color:var(--d-fg3)}',
'.dw-row{width:calc(100% - 18px);padding:0 10px 0 11px;cursor:default}',
'.dw-row .dw-tile img{left:-1px;top:-1px;width:22px;height:22px}',
'.dw-unseen{left:12.5px;top:.5px;width:7px;height:7px;background:#476CBF;box-shadow:inset 0 0 0 .5px #4061AB,0 0 0 1px #fff,0 0 0 2px rgba(0,0,0,.04),0 1px 1px rgba(0,0,0,.15)}',
'html[data-appearance="dark"] .dw-unseen{background:linear-gradient(#76B9FF,#4A9AF0);box-shadow:0 0 0 1px #1F1F1F,0 0 0 2px rgba(0,0,0,.04),0 1px 1px rgba(0,0,0,.15)}',
'.dw-pinmark{flex:0 0 11px;display:inline-flex;justify-content:center;color:var(--d-fg3)}',
'.dw-todo{display:inline-flex;align-items:center;gap:2.5px;color:rgba(var(--d-fg-rgb),.45);font:500 10.5px/1 var(--d-font);font-variant-numeric:tabular-nums}.dw-row.sel .dw-todo{color:rgba(var(--d-fg-rgb),.6)}',
'.dw-trail{position:relative;flex:0 0 14px;height:22px;display:inline-flex;align-items:center;justify-content:flex-end}',
'.dw-dots i{width:3px;height:3px;background:var(--d-fg);animation-duration:.9s}.dw-dots{gap:2.5px}.dw-dots i:nth-child(2){animation-delay:.3s}.dw-dots i:nth-child(3){animation-delay:.6s}',
'.dw-x{position:absolute;right:-6px;top:0;display:none;align-items:center;justify-content:center;width:22px;height:22px;padding:0;border:0;border-radius:50%;background:none;color:rgba(var(--d-fg-rgb),.7)}',
'.dw-x:hover{color:var(--d-fg);background:rgba(var(--d-fg-rgb),.075)}.dw-row:hover .dw-x{display:inline-flex}.dw-row:hover .dw-trail .dw-dots{display:none}',
'.dw-row.draft .dw-cap i{color:var(--d-accent)}.dw-row.draft .dw-tile{display:inline-flex;align-items:center;justify-content:center;border-radius:5px;background:var(--d-pill);color:var(--d-fg3)}.dw-row.draft.sel .dw-tile{background:var(--d-accent-soft);color:var(--d-accent)}',
'.dw-rename{flex:1 1 auto;min-width:0;height:24px;margin:0 -6px;padding:0 8px;border:1px solid var(--d-accent);border-radius:12px;outline:0;background:var(--d-raised);color:var(--d-fg);font:400 13px/1 var(--d-font)}',
'.dw-ghead .dw-rename{height:22px;margin:0 0 0 -10px;font:500 11px/1 var(--d-font)}',
// A dragged tab (DeckSidebarTabDrag): its capsule, the rows making room, the session it would go into.
'.dw-row.dw-lifted{opacity:0}.dw-row.dw-shift{transition:transform .28s cubic-bezier(.2,.9,.3,1)}',
'.dw-ghost{position:fixed;z-index:50;margin:0;pointer-events:none;border-radius:16px;background:var(--d-raised);box-shadow:0 3px 10px rgba(0,0,0,.16),0 0 0 .5px var(--d-border)}',
'html[data-appearance="dark"] .dw-ghost{box-shadow:0 3px 10px rgba(0,0,0,.45),0 0 0 .5px var(--d-border)}',
'.dw-group.dw-drop{position:relative}.dw-group.dw-drop::before{content:"";position:absolute;top:0;bottom:0;left:4px;right:4px;border-radius:8px;pointer-events:none;background:color-mix(in srgb,var(--d-accent) 12%,transparent);box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--d-accent) 45%,transparent)}',
'.dw-insert{position:fixed;z-index:49;height:2px;border-radius:1px;background:var(--d-accent);pointer-events:none}',
'.dw-newdrop{display:flex;align-items:center;justify-content:center;height:28px;margin:6px 4px 0;border:1px dashed color-mix(in srgb,var(--d-accent) 45%,transparent);border-radius:8px;background:color-mix(in srgb,var(--d-accent) 12%,transparent);color:var(--d-accent);font:500 11px/1 var(--d-font)}',
'.dw-nomatch{height:32px;display:flex;align-items:center;padding-left:22px;color:var(--d-fg3);font-size:11.5px}',
// Activity (DeckSidebarActivity): groups by state, rows of two lines.
'.dw-agroup{display:flex;align-items:center;gap:6px;height:25px;margin-bottom:1px;position:relative;top:-2px;padding-left:22px;color:rgba(var(--d-fg-rgb),.5);font:500 11px/1 var(--d-font)}.dw-agroup i{width:4px;height:4px;border-radius:50%;background:rgb(183,80,86)}',
'.dw-arow{height:46px}.dw-arow .dw-cap{opacity:1;display:flex;flex-direction:column;gap:2px;-webkit-mask-image:none;mask-image:none}',
'.dw-arow .dw-cap b{font:400 12px/15px var(--d-font);overflow:hidden;text-overflow:ellipsis}.dw-arow.sel .dw-cap b{font-weight:500}',
'.dw-arow .dw-cap small{font:500 11px/14px var(--d-font);color:rgba(var(--d-fg-rgb),.5);overflow:hidden;text-overflow:ellipsis}',
'.dw-age{flex:0 0 auto;font:500 11px/1 var(--d-font);color:rgba(var(--d-fg-rgb),.42)}',
'.dw-aempty{padding:8px 22px;color:var(--d-fg3);font-size:12px}',
// The sidebar's footer: the filter, New Session, a remote host.
'.dw-sfoot{position:absolute;left:0;right:0;bottom:0;display:flex;align-items:center;gap:2px;height:30px;padding:0 9px 10px 10px;background:var(--d-canvas)}',
'.dw-side{display:flex;flex-direction:column}.dw-list{flex:1;margin-bottom:40px}',
'.dw-filter{display:flex;align-items:center;flex:0 0 auto;height:30px;border-radius:15px;color:rgba(var(--d-fg-rgb),.7)}',
'.dw-filter input{display:none;flex:1;min-width:0;border:0;outline:0;background:none;color:var(--d-fg);font:12px/1 var(--d-font)}',
'.dw-filter.open{flex:1 1 auto;background:rgba(var(--d-fg-rgb),.05);padding-right:6px}.dw-filter.open input{display:block}.dw-filter.active{box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--d-accent) 45%,transparent)}',
'.dw-filter.active>.dw-ibtn{color:var(--d-accent)}.dw-filter .clr{display:none;padding:0;border:0;background:none;color:var(--d-fg3)}.dw-filter.active .clr{display:inline-flex}',
'.dw-sfoot .sp{flex:1}.dw-filter.open~.sp{display:none}.dw-filter.active~.dw-ibtn.gp{display:none}',
// The header (DeckThreadHeaderView): band 44, its row centred 25 down; the actions at the right.
'.dw-head{border-bottom:1px solid var(--d-border);padding:7px 7px 0 10px;cursor:default}',
'.dw-head .dw-hicon{width:16px;height:16px;flex:0 0 16px}.dw-head .dw-hicon.pend{display:inline-flex;align-items:center;justify-content:center;border-radius:4px;background:var(--d-pill);box-shadow:inset 0 0 0 .65px var(--d-border);color:var(--d-fg3)}',
'.dw-head .t{max-width:60%;color:var(--d-fg)}.dw-head .dw-rename{height:22px;margin:0;font-size:12px;max-width:50%}',
'.dw-hact{margin-left:auto;display:flex;gap:2px}.dw-hact button{position:relative;display:inline-flex;align-items:center;justify-content:center;width:22px;height:22px;padding:0;border:0;border-radius:50%;background:none;color:rgba(var(--d-fg-rgb),.35)}',
'.dw-hact button:hover{color:rgba(var(--d-fg-rgb),.5);background:rgba(var(--d-fg-rgb),.04)}.dw-hact button.on{color:color-mix(in srgb,var(--d-accent) 77%,transparent);background:color-mix(in srgb,var(--d-accent) 6%,transparent)}',
// The body: the conversation, or the draft hero over a centred composer.
'.dw-body{flex:1;display:flex;flex-direction:column;min-height:0;position:relative}',
'.dw-main.draft .dw-scroll{display:none}.dw-hero{display:none}.dw-main.draft .dw-hero{display:flex;flex:1;flex-direction:column;justify-content:center;align-items:center;gap:22px;padding:0 20px;min-height:0}',
'.dw-hero h1{display:flex;align-items:baseline;gap:8px;margin:0;font:400 26px/1.25 var(--d-font);letter-spacing:-.3px;color:var(--d-fg);white-space:nowrap}',
'.dw-hero h1 button{display:inline-flex;align-items:baseline;gap:4px;padding:0;border:0;background:none;color:var(--d-fg);font:500 26px/1.25 var(--d-font);letter-spacing:-.3px}.dw-hero h1 button svg{color:var(--d-fg3);align-self:center}',
'.dw-hero .hh{display:flex;align-items:center;gap:5px;margin-top:-14px;color:var(--d-fg3);font-size:12px}',
'.dw-hero .dw-foot{width:100%;max-width:820px;padding:0;background:none}.dw-hero .dw-foot::before{display:none}',
'.dw-state0{display:flex;align-items:center;justify-content:center;gap:8px;margin:84px auto 0;color:var(--d-fg2);font-size:13px}',
'.dw-spin{width:13px;height:13px;border-radius:50%;border:1.6px solid var(--d-border2);border-top-color:var(--d-fg2);animation:dw-spin .8s linear infinite}@keyframes dw-spin{to{transform:rotate(360deg)}}',
'.dw-fresh{display:flex;flex-direction:column;align-items:center;gap:8px;margin:84px auto 0;max-width:460px;text-align:center}',
'.dw-fresh img{width:40px;height:40px}.dw-fresh b{font:600 16px/1.3 var(--d-font);color:var(--d-fg)}.dw-fresh code{font:12px var(--d-mono);color:var(--d-fg3)}.dw-fresh span{font-size:12.5px;line-height:1.5;color:var(--d-fg2)}',
// The toast (FugueDeckApp): a capsule 22 above the bottom.
'.dw-toast{position:absolute;left:50%;bottom:22px;z-index:20;transform:translate(-50%,8px);display:flex;align-items:center;gap:7px;padding:8px 14px;border-radius:18px;background:color-mix(in srgb,var(--d-raised) 96%,transparent);box-shadow:inset 0 0 0 1px var(--d-border2),0 6px 18px rgba(0,0,0,.12);font:500 12.5px/1.2 var(--d-font);opacity:0;pointer-events:none;transition:opacity .18s,transform .18s}',
'.dw-toast.show{opacity:1;transform:translate(-50%,0)}.dw-toast svg{color:var(--d-green)}.dw-toast.warn svg{color:var(--d-amber)}',
// The drop target over the composer's box (DeckComposerDropView): its rounded shape, a light tint,
// a dashed accent line on the box's border, a compact badge.
'.dw-drop{position:absolute;inset:-1px;z-index:3;display:none;align-items:center;justify-content:center;pointer-events:none;border-radius:16px;background:color-mix(in srgb,var(--d-accent) 6%,color-mix(in srgb,var(--d-comp) 82%,transparent))}',
'.dw-drop::before{content:"";position:absolute;inset:0;box-sizing:border-box;border:1.5px dashed color-mix(in srgb,var(--d-accent) 70%,transparent);border-radius:16px;background:color-mix(in srgb,var(--d-accent) 4%,transparent)}',
'.dw-drop.show{display:flex}.dw-drop .b{position:relative;display:inline-flex;align-items:center;gap:5px;max-width:calc(100% - 24px);box-sizing:border-box;padding:5px 11px;border-radius:999px;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 1px 4px rgba(0,0,0,.1);color:var(--d-fg);font:500 12.5px/1.2 var(--d-font);white-space:nowrap}',
'.dw-drop .b svg{flex:none;color:var(--d-accent)}.dw-drop .b svg *{stroke-width:1.4}.dw-drop .b span{overflow:hidden;text-overflow:ellipsis}html[data-appearance="dark"] .dw-drop{background:color-mix(in srgb,var(--d-accent) 10%,color-mix(in srgb,var(--d-comp) 80%,transparent))}',
'html[data-appearance="dark"] .dw-drop::before{border-color:color-mix(in srgb,var(--d-accent) 80%,transparent);background:color-mix(in srgb,var(--d-accent) 6%,transparent)}html[data-appearance="dark"] .dw-drop .b{box-shadow:inset 0 0 0 1px var(--d-border2),0 1px 4px rgba(0,0,0,.4)}',
// The command palette (DeckCommandPaletteView).
'.dw-pscrim{position:absolute;inset:0;z-index:30;background:rgba(0,0,0,.24)}html[data-appearance="dark"] .dw-pscrim{background:rgba(0,0,0,.52)}',
'.dw-pal{position:absolute;left:calc(50% - 280px);top:88px;width:560px;border-radius:14px;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 18px 48px rgba(0,0,0,.25);overflow:hidden}',
'.dw-pal .ph{display:flex;align-items:center;gap:9px;padding:13px 14px;border-bottom:1px solid var(--d-border);color:var(--d-fg3)}',
'.dw-pal input{flex:1;border:0;outline:0;background:none;color:var(--d-fg);font:14px/1.2 var(--d-font)}',
'.dw-kc{display:inline-flex;align-items:center;padding:2px 5px;border-radius:4px;background:var(--d-pill);color:var(--d-fg3);font:500 10px/1.2 var(--d-mono)}',
'.dw-pal .pl{max-height:340px;overflow-y:auto;padding:6px}',
'.dw-prow{display:flex;align-items:center;gap:10px;padding:7px 9px;border-radius:8px;color:var(--d-fg)}.dw-prow.sel{background:var(--d-sel)}',
'.dw-prow .pi{flex:0 0 18px;display:inline-flex;justify-content:center;color:var(--d-fg2)}.dw-prow .pi img{width:18px;height:18px}',
'.dw-prow .pt{flex:1;min-width:0;display:flex;flex-direction:column;gap:2px}.dw-prow .pt b{font:500 13px/1.25 var(--d-font);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.dw-prow .pt small{font-size:11.5px;color:var(--d-fg3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.dw-prow .cur{color:var(--d-accent);font-size:11px}',
'.dw-pal .pf{padding:8px 14px;border-top:1px solid var(--d-border);color:var(--d-fg3);font-size:11px}.dw-pal .pe{padding:22px;text-align:center;color:var(--d-fg3);font-size:12.5px}',
// The sidebar's symbols (SF): host header (DeckHostHeaderRow), Activity's groups, close, the eye's dot.
'.dw-host{gap:5px}.dw-host .sp{flex:1 1 4px}.dw-host .hc{display:inline-flex}.dw-host .hc[hidden]{display:none}',
'.dw-host .hc svg{transform:rotate(90deg);transition:transform .15s}.dw-host.closed .hc svg{transform:none}',
'.dw-host .gb{display:inline-flex;align-items:center;justify-content:center;flex:0 0 22px;width:22px;height:22px;margin:0;padding:0;border:0;background:none;opacity:0}',
'.dw-host .hs{color:var(--d-fg)}.dw-host:hover .hs{opacity:1}.dw-host .hm{margin-left:0;color:var(--d-fg3)}.dw-host:hover .hm,.dw-host.offline .hm{opacity:1}',
'.dw-agroup{gap:4px;padding-right:8px}.dw-agroup>span{margin-right:0}.dw-agroup i{margin-left:0}',
'.dw-agroup .gb{display:inline-flex;align-items:center;justify-content:center;width:22px;height:22px;margin-left:auto;padding:0;border:0;background:none;color:rgba(var(--d-fg-rgb),.5);opacity:0}',
'.dw-agroup:hover .gb,.dw-agroup.closed .gb{opacity:1}.dw-agroup .gb:hover{color:var(--d-fg)}.dw-agroup .gb svg{transform:rotate(90deg);transition:transform .15s}.dw-agroup.closed .gb svg{transform:none}',
'.dw-x:hover{background:radial-gradient(circle 10px at center,rgba(var(--d-fg-rgb),.075) 99%,transparent 100%)}',
'.dw-ibtn .dw-udot{left:calc(50% + 4px);top:calc(50% - 8px)}.dw-ibtn .dw-udot[hidden]{display:none}',
'.dw-pinmark{flex:0 0 11px;height:11px;align-items:center}',
// Deck's unseen dot over a tile: centred 7 pt right of and 5 pt above its centre (as rendered).
'.dw-tile>.dw-unseen,.dw-atile>.dw-unseen{left:13px;top:1px}',
// The footer: its row centred 25 pt over the bottom edge, 6 pt between the buttons (DeckSidebarFooter).
'.dw-sfoot{box-sizing:content-box;gap:6px}',
// A new tab's tile: the program tiles' rounded rect, sparkles in their glyph box.
'.dw-row.draft .dw-tile{background:none;border-radius:0;color:var(--d-fg3)}.dw-row.draft.sel .dw-tile{background:none;color:var(--d-accent)}.dw-row.draft .dw-tile svg{position:relative}',
'.dw-row.draft .dw-tile b{position:absolute;left:-.825px;top:1.175px;width:21.65px;height:17.65px;box-sizing:border-box;border:.65px solid var(--d-border);border-radius:5.325px;background:var(--d-pill)}',
'.dw-row.draft.sel .dw-tile b{border-color:color-mix(in srgb,var(--d-accent) 42%,transparent);background:var(--d-accent-soft)}',
// Activity's agent tile (DeckAgentIconRenderer.renderTileImage, 20 pt).
'.dw-atile{position:relative;flex:0 0 20px;width:20px;height:20px}.dw-atile>u{position:absolute;display:block;left:50%;top:50%}.dw-atile>u img{display:block;width:100%;height:100%}',
'.dw-host .hm{color:rgba(0,0,0,.85)}html[data-appearance="dark"] .dw-host .hm{color:rgba(255,255,255,.85)}'
];
// SF Symbols the chrome uses, drawn on the 12-unit grid of GLYPH.
var UI_GLYPH={
  plus:'<path d="M6 1.8v8.4M1.8 6h8.4"/>',
  reload:'<path d="M9.8 6.4A3.8 3.8 0 1 1 8.6 3.3M8.8 1.4v2.2H6.6"/>',
  command:'<path d="M4.2 4.2h3.6v3.6H4.2zM4.2 4.2V3a1.2 1.2 0 1 0-1.2 1.2zM7.8 4.2V3A1.2 1.2 0 1 1 9 4.2zM4.2 7.8V9A1.2 1.2 0 1 1 3 7.8zM7.8 7.8V9A1.2 1.2 0 1 0 9 7.8z"/>',
  pin:'<path d="M4 1.4h4M4.7 1.4l-.5 3.6L2.6 6.8h6.8L7.8 5l-.5-3.6M6 6.8v3.8"/>',
  pinslash:'<path d="M4 1.4h4M4.7 1.4l-.5 3.6L2.6 6.8h6.8L7.8 5l-.5-3.6M6 6.8v3.8M1.4 1.4l9.2 9.2"/>',
  xmark:'<path d="M3 3l6 6M9 3L3 9"/>',
  chevdown:'<path d="M3 4.6L6 7.8l3-3.2"/>',
  laptop:'<rect x="2.4" y="2.6" width="7.2" height="5" rx=".8"/><path d="M1 9.4h10"/>',
  server:'<rect x="1.6" y="2" width="8.8" height="3.4" rx=".9"/><rect x="1.6" y="6.6" width="8.8" height="3.4" rx=".9"/><circle class="f" cx="3.4" cy="3.7" r=".5"/><circle class="f" cx="3.4" cy="8.3" r=".5"/>',
  stackplus:'<rect x="1.4" y="3.6" width="7" height="6.4" rx="1"/><path d="M3 2.2h6.4a1 1 0 0 1 1 1v4.4M9.6 .4v3M8.1 1.9h3"/>',
  sideleft:'<rect x="1" y="2" width="10" height="8" rx="1.6"/><path d="M4.4 2v8M2.2 4h1.2M2.2 5.4h1.2"/>',
  sideright:'<rect x="1" y="2" width="10" height="8" rx="1.6"/><path d="M7.6 2v8M8.6 4h1.2M8.6 5.4h1.2"/>',
  ellipsis:'<circle class="f" cx="2.6" cy="6" r=".85"/><circle class="f" cx="6" cy="6" r=".85"/><circle class="f" cx="9.4" cy="6" r=".85"/>',
  speakerslash:'<path d="M1.6 4.4h1.8L6 2.2v7.6L3.4 7.6H1.6zM8 4.4l2.6 3.2M10.6 4.4L8 7.6"/>',
  speaker:'<path d="M1.6 4.4h1.8L6 2.2v7.6L3.4 7.6H1.6zM8 4.2a2.6 2.6 0 0 1 0 3.6M9.4 3a4.4 4.4 0 0 1 0 6"/>',
  link:'<path d="M5 7l2-2M4.4 5.4L3.2 6.6a1.8 1.8 0 0 0 2.5 2.5L6.9 8M7.6 6.6l1.2-1.2a1.8 1.8 0 0 0-2.5-2.5L5.1 4"/>',
  squp:'<rect x="1.6" y="1.6" width="8.8" height="8.8" rx="1.8"/><path d="M6 8.4V3.6M4 5.6l2-2 2 2"/>',
  sqdown:'<rect x="1.6" y="1.6" width="8.8" height="8.8" rx="1.8"/><path d="M6 3.6v4.8M4 6.4l2 2 2-2"/>',
  macwindow:'<rect x="1.2" y="2" width="9.6" height="8" rx="1.4"/><path d="M1.2 4.2h9.6"/>',
  folder:'<path d="M1.2 3.2a1 1 0 0 1 1-1h2.4l1 1.2h4.2a1 1 0 0 1 1 1v4.6a1 1 0 0 1-1 1H2.2a1 1 0 0 1-1-1z"/>',
  safari:'<circle cx="6" cy="6" r="4.8"/><path d="M8.2 3.8L6.8 6.8 3.8 8.2 5.2 5.2z"/>',
  at:'<circle cx="6" cy="6" r="1.9"/><path d="M7.9 6v.8a1.3 1.3 0 0 0 2.6 0V6A4.5 4.5 0 1 0 8.4 9.8"/>',
  clip:'<path d="M9.4 5.4L5.6 9.2a2.3 2.3 0 0 1-3.3-3.3l4-4a1.5 1.5 0 0 1 2.2 2.2L4.6 8a.7.7 0 0 1-1-1l3.4-3.4"/>',
  slashc:'<circle cx="6" cy="6" r="4.8"/><path d="M7.4 3.4L4.6 8.6"/>',
  plusminus:'<path d="M6 1.8v4.4M3.8 4h4.4M3.8 9.6h4.4"/>',
  qbubble:'<path d="M2 2h8a1 1 0 0 1 1 1v4.6a1 1 0 0 1-1 1H5.4L3 10.4V8.6H2a1 1 0 0 1-1-1V3a1 1 0 0 1 1-1z"/><path d="M5 4.4a1 1 0 1 1 1.4.9c-.4.2-.4.5-.4.8"/><circle class="f" cx="6" cy="7.3" r=".45"/>',
  shield:'<path class="f" d="M6 .9l4.4 1.7v3.2c0 2.6-1.9 4.5-4.4 5.3C3.5 10.3 1.6 8.4 1.6 5.8V2.6z"/><path d="M6 3.4v2.8" style="stroke:var(--d-raised)"/><circle cx="6" cy="7.9" r=".5" style="fill:var(--d-raised);stroke:none"/>',
  sq:'<rect x="2" y="2" width="8" height="8" rx="1.8"/>',sqcheck:'<rect class="f" x="1.6" y="1.6" width="8.8" height="8.8" rx="2"/><path d="M3.8 6.1l1.6 1.6 2.9-3.2" style="stroke:var(--d-raised)"/>',
  circ:'<circle cx="6" cy="6" r="4.6"/>',radio:'<circle cx="6" cy="6" r="4.6"/><circle class="f" cx="6" cy="6" r="2.4"/>',
  arrowsw:'<path d="M2 4h7.4M7.4 2l2 2-2 2M10 8H2.6M4.6 6l-2 2 2 2"/>',
  turnright:'<path d="M2.4 10V6.4A2.4 2.4 0 0 1 4.8 4h5M7.6 1.8L9.8 4 7.6 6.2"/>',
  squarepen:'<path d="M10 6.4V9.6a.8.8 0 0 1-.8.8H2.4a.8.8 0 0 1-.8-.8V2.8a.8.8 0 0 1 .8-.8h3.2"/><path d="M9 1.2l1.8 1.8L6.4 7.4l-2.2.4.4-2.2z"/>',
  network:'<circle cx="6" cy="2.4" r="1.2"/><circle cx="2.4" cy="9.6" r="1.2"/><circle cx="9.6" cy="9.6" r="1.2"/><path d="M6 3.6v2.6M6 6.2L2.4 8.4M6 6.2l3.6 2.2"/>',
  sun:'<circle cx="6" cy="6" r="2.2"/><path d="M6 .8v1.4M6 9.8v1.4M.8 6h1.4M9.8 6h1.4M2.3 2.3l1 1M8.7 8.7l1 1M2.3 9.7l1-1M8.7 3.3l1-1"/>',
  moon:'<path d="M9.8 7.6A4.6 4.6 0 0 1 4.4 2.2 4.6 4.6 0 1 0 9.8 7.6z"/>',
  photo:'<rect x="1.2" y="2" width="9.6" height="8" rx="1.4"/><circle cx="4" cy="4.8" r=".9"/><path d="M1.6 9l3-2.6 2 1.6 1.6-1.4 2.4 2"/>',
  textquote:'<path d="M1.4 3h9.2M4.4 6h6.2M4.4 9h6.2M1.6 5.4v4"/>',
  checkfill:'<circle class="f" cx="6" cy="6" r="5"/><path d="M3.9 6.1l1.5 1.5 2.8-3" style="stroke:var(--d-raised)"/>',
  bolt:'<path d="M6 .9l4.4 1.7v3.2c0 2.6-1.9 4.5-4.4 5.3C3.5 10.3 1.6 8.4 1.6 5.8V2.6z"/><path d="M6.6 3.2L4.6 6.2h2L5.4 8.8"/>',
  branch:'<circle cx="3.2" cy="2.6" r="1.2"/><circle cx="3.2" cy="9.4" r="1.2"/><circle cx="8.8" cy="4.4" r="1.2"/><path d="M3.2 3.8v4.4M8.8 5.6c0 2-5.6 1.2-5.6 2.6"/>'
};
Object.keys(UI_GLYPH).forEach(function(k){GLYPH[k]=UI_GLYPH[k];});
// The SF Symbols of Deck's sidebar (DeckSidebarSymbols), keyed "name size weight": each symbol's own
// outline at that size and weight, as CoreUI draws it (width, height in points, the drawing; a 4th
// number is the viewBox of a drawing scaled to fit). Read with sfIcon; the drawing is marked
// data-sf, which web-deck-ui.py's icons check compares with Deck's list.
var SF={
  'plus 13 medium':[10.62,10.63,"<path class='f' d='M6.02 9.91L6.02 .71C6.02 .33 5.7 0 5.31 0C4.92 0 4.6 .33 4.6 .71L4.6 9.91C4.6 10.3 4.92 10.63 5.31 10.63C5.7 10.63 6.02 10.3 6.02 9.91ZM.71 6.03L9.91 6.03C10.3 6.03 10.62 5.7 10.62 5.31C10.62 4.92 10.3 4.6 9.91 4.6L.71 4.6C.32 4.6 0 4.92 0 5.31C0 5.7 .32 6.03 .71 6.03Z'/>"],
  'command 13 medium':[12.09,12.06,"<path class='f' d='M2.35 12.06C3.66 12.06 4.7 11 4.7 9.71L4.7 2.36C4.7 1.06 3.65 0 2.35 0C1.05 0 0 1.06 0 2.36C0 3.66 1.05 4.69 2.35 4.69L4.12 4.69C4.43 4.69 4.69 4.44 4.69 4.12C4.69 3.8 4.43 3.55 4.12 3.55L2.37 3.55C1.71 3.55 1.17 3.01 1.17 2.36C1.17 1.7 1.7 1.17 2.35 1.17C3 1.17 3.54 1.71 3.54 2.37L3.54 9.69C3.54 10.36 3 10.89 2.35 10.89C1.7 10.89 1.17 10.36 1.17 9.7C1.17 9.05 1.71 8.51 2.37 8.51L9.72 8.51C10.38 8.51 10.92 9.05 10.92 9.7C10.92 10.36 10.39 10.89 9.74 10.89C9.09 10.89 8.56 10.36 8.56 9.69L8.56 2.37C8.56 1.71 9.09 1.17 9.74 1.17C10.39 1.17 10.92 1.7 10.92 2.36C10.92 3.01 10.38 3.55 9.72 3.55L4.12 3.55C3.8 3.55 3.55 3.8 3.55 4.12C3.55 4.44 3.8 4.69 4.12 4.69L9.74 4.69C11.04 4.69 12.09 3.66 12.09 2.36C12.09 1.06 11.04 0 9.74 0C8.44 0 7.39 1.06 7.39 2.36L7.39 9.71C7.39 11.01 8.44 12.06 9.74 12.06C11.04 12.06 12.09 11.01 12.09 9.71C12.09 8.4 11.04 7.38 9.74 7.38L2.35 7.38C1.05 7.38 0 8.4 0 9.71C0 11.01 1.05 12.06 2.35 12.06Z'/>"],
  'eye 13 medium':[17.44,10.99,"<path class='f' d='M8.72 10.99C13.92 10.99 17.44 6.79 17.44 5.49C17.44 4.19 13.92 0 8.72 0C3.59 0 0 4.19 0 5.49C0 6.79 3.59 10.99 8.72 10.99ZM8.72 9.76C4.66 9.76 1.44 6.38 1.44 5.49C1.44 4.75 4.66 1.22 8.72 1.22C12.77 1.22 15.99 4.75 15.99 5.49C15.99 6.38 12.77 9.76 8.72 9.76ZM8.72 8.91C10.61 8.91 12.15 7.37 12.15 5.48C12.15 3.59 10.61 2.05 8.72 2.05C6.83 2.05 5.29 3.58 5.29 5.48C5.29 7.37 6.83 8.91 8.72 8.91ZM8.72 6.59C8.11 6.59 7.61 6.09 7.61 5.49C7.61 4.88 8.11 4.38 8.72 4.38C9.33 4.38 9.82 4.88 9.82 5.49C9.82 6.09 9.33 6.59 8.72 6.59Z'/>"],
  'sidebar.left 13 medium':[15.03,11.85,"<path class='f' d='M5.04 10.81L6.23 10.81L6.23 1.04L5.04 1.04ZM2.74 11.85L12.43 11.85C14.07 11.85 15.03 10.85 15.03 9.11L15.03 2.74C15.03 1 14.07 0 12.43 0L2.74 0C1 0 0 1 0 2.74L0 9.11C0 10.85 1 11.85 2.74 11.85ZM2.8 10.6C1.82 10.6 1.24 10.03 1.24 9.04L1.24 2.8C1.24 1.82 1.82 1.25 2.8 1.25L12.23 1.25C13.22 1.25 13.79 1.82 13.79 2.8L13.79 9.04C13.79 10.03 13.22 10.6 12.23 10.6ZM3.8 3.57C4.03 3.57 4.21 3.38 4.21 3.16C4.21 2.95 4.03 2.77 3.8 2.77L2.5 2.77C2.27 2.77 2.08 2.95 2.08 3.16C2.08 3.38 2.27 3.57 2.5 3.57ZM3.8 5.27C4.03 5.27 4.21 5.08 4.21 4.86C4.21 4.65 4.03 4.46 3.8 4.46L2.5 4.46C2.27 4.46 2.08 4.65 2.08 4.86C2.08 5.08 2.27 5.27 2.5 5.27ZM3.8 6.97C4.03 6.97 4.21 6.78 4.21 6.57C4.21 6.35 4.03 6.17 3.8 6.17L2.5 6.17C2.27 6.17 2.08 6.35 2.08 6.57C2.08 6.78 2.27 6.97 2.5 6.97Z'/>"],
  'laptopcomputer 10.5 semibold':[15.32,8.75,"<path class='f' d='M0 8.04C0 8.43 .32 8.75 .7 8.75L14.62 8.75C15.01 8.75 15.32 8.43 15.32 8.04C15.32 7.65 15.01 7.34 14.62 7.34L13.57 7.34L13.57 1.32C13.57 .47 13.09 0 12.24 0L3.09 0C2.26 0 1.76 .47 1.76 1.32L1.76 7.34L.7 7.34C.32 7.34 0 7.65 0 8.04ZM2.9 7.34L2.9 1.61C2.9 1.29 3.06 1.14 3.37 1.14L11.95 1.14C12.27 1.14 12.43 1.29 12.43 1.61L12.43 7.34Z'/><path class='f' style='opacity:.25' d='M2.9 7.34V1.61C2.9 1.3 3.06 1.14 3.37 1.14H11.96C12.27 1.14 12.43 1.3 12.43 1.61V7.34Z'/>"],
  'globe 10.5 semibold':[10.69,10.69,"<path class='f' d='M5.34 10.69C8.3 10.69 10.69 8.3 10.69 5.34C10.69 2.39 8.3 0 5.34 0C2.4 0 0 2.39 0 5.34C0 8.3 2.4 10.69 5.34 10.69ZM5.34 9.77C2.9 9.77 .92 7.79 .92 5.34C.92 2.9 2.9 .91 5.34 .91C7.79 .91 9.77 2.9 9.77 5.34C9.77 7.79 7.79 9.77 5.34 9.77Z'/><path class='f' d='M5.34 10.18C6.81 10.18 7.99 8.09 7.99 5.36C7.99 2.61 6.81 .52 5.34 .52C3.88 .52 2.7 2.61 2.7 5.36C2.7 8.09 3.88 10.18 5.34 10.18ZM5.34 9.47C4.37 9.47 3.47 7.51 3.47 5.36C3.47 3.17 4.37 1.22 5.34 1.22C6.32 1.22 7.23 3.17 7.23 5.36C7.23 7.51 6.32 9.47 5.34 9.47Z'/><path class='f' d='M5.34 10.38C5.55 10.38 5.72 10.21 5.72 10.01L5.72 .71C5.72 .5 5.55 .34 5.34 .34C5.14 .34 4.97 .5 4.97 .71L4.97 10.01C4.97 10.21 5.14 10.38 5.34 10.38ZM2.15 8.6C2.81 8.09 3.96 7.8 5.34 7.8C6.73 7.8 7.88 8.09 8.54 8.6C8.7 8.73 8.93 8.73 9.07 8.58C9.21 8.44 9.2 8.2 9.05 8.06C8.36 7.45 6.94 7.05 5.34 7.05C3.75 7.05 2.33 7.45 1.64 8.06C1.49 8.2 1.49 8.44 1.62 8.58C1.77 8.73 1.99 8.73 2.15 8.6ZM.77 5.72L9.99 5.72C10.2 5.72 10.37 5.55 10.37 5.34C10.37 5.14 10.2 4.97 9.99 4.97L.77 4.97C.57 4.97 .4 5.14 .4 5.34C.4 5.55 .57 5.72 .77 5.72ZM5.34 3.67C6.94 3.67 8.36 3.26 9.05 2.66C9.2 2.51 9.21 2.28 9.07 2.13C8.93 1.99 8.7 1.99 8.54 2.12C7.88 2.63 6.73 2.92 5.34 2.92C3.96 2.92 2.81 2.63 2.15 2.12C1.99 1.99 1.77 1.99 1.62 2.13C1.49 2.28 1.49 2.51 1.64 2.66C2.33 3.26 3.75 3.67 5.34 3.67Z'/>"],
  'chevron.right 9 bold':[5.65,8.04,"<g transform='translate(.88 0)'><path class='f' d='M4.77 4.02C4.77 3.8 4.7 3.62 4.51 3.45L1.19 .2C1.06 .06 .9 0 .71 0C.32 0 0 .31 0 .7C0 .89 .08 1.07 .23 1.21L3.12 4.02L.23 6.83C.08 6.97 0 7.15 0 7.35C0 7.73 .32 8.04 .71 8.04C.9 8.04 1.06 7.98 1.19 7.85L4.51 4.59C4.7 4.42 4.77 4.24 4.77 4.02Z'/></g>"],
  'rectangle.stack.badge.plus 11.5 medium':[15.32,14.29,"<mask id='sf-s7-7' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M2.89 12.41C2.66 12.41 2.5 12.26 2.5 12.03L2.5 10.97L1.44 10.97C1.21 10.97 1.06 10.81 1.06 10.58C1.06 10.35 1.21 10.2 1.44 10.2L2.5 10.2L2.5 9.14C2.5 8.91 2.66 8.75 2.89 8.75C3.12 8.75 3.27 8.91 3.27 9.14L3.27 10.2L4.34 10.2C4.56 10.2 4.72 10.35 4.72 10.58C4.72 10.81 4.56 10.97 4.34 10.97L3.27 10.97L3.27 12.03C3.27 12.26 3.12 12.41 2.89 12.41Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s7-7)'><mask id='sf-s7-5' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M2.89 14.26C4.9 14.26 6.57 12.59 6.57 10.58C6.57 8.56 4.91 6.9 2.89 6.9C.87 6.9-.8 8.56-.8 10.58C-.8 12.6 .86 14.26 2.89 14.26Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s7-5)'><mask id='sf-s7-3' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M4.18 13.63L12.36 13.63C14.08 13.63 15.11 12.6 15.11 10.89L15.11 5.12C15.11 3.41 14.08 2.38 12.36 2.38L4.18 2.38C2.46 2.38 1.42 3.41 1.42 5.12L1.42 10.89C1.42 12.6 2.46 13.63 4.18 13.63Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s7-3)'><mask id='sf-s7-1' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M4.69 9.79L11.85 9.79C12.99 9.79 13.76 9.04 13.76 7.9L13.76 2.65C13.76 1.51 12.99 .76 11.85 .76L4.69 .76C3.55 .76 2.78 1.51 2.78 2.65L2.78 7.9C2.78 9.04 3.55 9.79 4.69 9.79Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s7-1)'><path class='f' d='M5.53 5.65L11 5.65C11.52 5.65 11.82 5.35 11.82 4.84L11.82 .81C11.82 .3 11.52 0 11 0L5.53 0C5.02 0 4.71 .3 4.71 .81L4.71 4.84C4.71 5.35 5.02 5.65 5.53 5.65Z'/></g><path class='f' d='M4.64 9.01L11.9 9.01C12.58 9.01 12.97 8.62 12.97 7.95L12.97 2.6C12.97 1.93 12.58 1.54 11.9 1.54L4.64 1.54C3.96 1.54 3.57 1.93 3.57 2.6L3.57 7.95C3.57 8.62 3.96 9.01 4.64 9.01Z'/></g><path class='f' d='M4.18 12.71L12.36 12.71C13.57 12.71 14.2 12.09 14.2 10.89L14.2 5.12C14.2 3.93 13.57 3.3 12.36 3.3L4.18 3.3C2.97 3.3 2.34 3.92 2.34 5.12L2.34 10.89C2.34 12.09 2.97 12.71 4.18 12.71ZM4.25 11.62C3.73 11.62 3.44 11.34 3.44 10.8L3.44 5.21C3.44 4.67 3.73 4.4 4.25 4.4L12.29 4.4C12.81 4.4 13.1 4.67 13.1 5.21L13.1 10.8C13.1 11.34 12.81 11.62 12.29 11.62Z'/></g><path class='f' d='M2.89 13.47C4.46 13.47 5.78 12.16 5.78 10.58C5.78 9 4.47 7.69 2.89 7.69C1.31 7.69 0 9 0 10.58C0 12.17 1.31 13.47 2.89 13.47Z'/></g>"],
  'ellipsis 13 regular':[11.84,2.41,"<path class='f' d='M10.64 2.41C11.31 2.41 11.84 1.87 11.84 1.21C11.84 .54 11.31 0 10.64 0C9.97 0 9.43 .54 9.43 1.21C9.43 1.87 9.97 2.41 10.64 2.41Z'/><path class='f' d='M5.92 2.41C6.59 2.41 7.12 1.87 7.12 1.21C7.12 .54 6.59 0 5.92 0C5.26 0 4.72 .54 4.72 1.21C4.72 1.87 5.26 2.41 5.92 2.41Z'/><path class='f' d='M1.21 2.41C1.87 2.41 2.41 1.87 2.41 1.21C2.41 .54 1.87 0 1.21 0C.54 0 0 .54 0 1.21C0 1.87 .54 2.41 1.21 2.41Z'/>"],
  'plus.circle 13 regular':[12.95,12.95,"<path class='f' d='M6.47 12.95C10.05 12.95 12.95 10.05 12.95 6.47C12.95 2.9 10.05 0 6.47 0C2.9 0 0 2.9 0 6.47C0 10.05 2.9 12.95 6.47 12.95ZM6.47 11.87C3.49 11.87 1.08 9.46 1.08 6.47C1.08 3.49 3.49 1.08 6.47 1.08C9.46 1.08 11.87 3.49 11.87 6.47C11.87 9.46 9.46 11.87 6.47 11.87Z'/><path class='f' d='M7 8.87L7 4.07C7 3.75 6.78 3.52 6.46 3.52C6.15 3.52 5.94 3.75 5.94 4.07L5.94 8.87C5.94 9.19 6.15 9.41 6.46 9.41C6.78 9.41 7 9.19 7 8.87ZM4.07 7L8.87 7C9.19 7 9.41 6.79 9.41 6.47C9.41 6.16 9.19 5.94 8.87 5.94L4.07 5.94C3.75 5.94 3.53 6.16 3.53 6.47C3.53 6.79 3.75 7 4.07 7Z'/>"],
  'chevron.right 11 semibold':[6.62,9.65,"<g transform='translate(1 0)'><path class='f' d='M5.62 4.82C5.62 4.6 5.54 4.42 5.36 4.25L1.23 .21C1.1 .07 .93 0 .73 0C.33 0 0 .32 0 .72C0 .92 .08 1.1 .23 1.25L3.9 4.82L.23 8.4C.09 8.54 0 8.72 0 8.93C0 9.33 .33 9.65 .73 9.65C.93 9.65 1.1 9.58 1.23 9.44L5.36 5.4C5.54 5.22 5.62 5.04 5.62 4.82Z'/></g>"],
  'pin.fill 9 regular':[6.82,10.24,"<path class='f' d='M0 6.34C0 6.71 .25 6.96 .65 6.96L3.02 6.96L3.02 9.01C3.02 9.69 3.3 10.24 3.41 10.24C3.52 10.24 3.8 9.69 3.8 9.01L3.8 6.96L6.18 6.96C6.57 6.96 6.82 6.71 6.82 6.34C6.82 5.41 6.08 4.43 4.85 3.99L4.7 1.97C5.34 1.6 5.87 1.19 6.1 .9C6.21 .75 6.27 .6 6.27 .47C6.27 .2 6.06 0 5.76 0L1.07 0C.76 0 .56 .2 .56 .47C.56 .6 .61 .75 .73 .9C.95 1.19 1.48 1.6 2.12 1.97L1.98 3.99C.74 4.43 0 5.41 0 6.34Z'/>"],
  'pin.fill 8.5 regular':[6.45,9.67,"<path class='f' d='M0 5.99C0 6.34 .24 6.57 .61 6.57L2.86 6.57L2.86 8.51C2.86 9.15 3.12 9.67 3.22 9.67C3.32 9.67 3.59 9.15 3.59 8.51L3.59 6.57L5.84 6.57C6.21 6.57 6.45 6.34 6.45 5.99C6.45 5.11 5.74 4.19 4.58 3.76L4.44 1.86C5.05 1.51 5.54 1.12 5.76 .85C5.87 .71 5.92 .56 5.92 .44C5.92 .19 5.73 0 5.44 0L1.01 0C.72 0 .53 .19 .53 .44C.53 .56 .58 .71 .68 .85C.9 1.12 1.4 1.51 2 1.86L1.87 3.76C.7 4.19 0 5.11 0 5.99Z'/>"],
  'checklist 8.5 semibold':[9.68,8.53,"<path class='f' d='M5.11 7.1L9.24 7.1C9.49 7.1 9.68 6.9 9.68 6.66C9.68 6.42 9.49 6.23 9.24 6.23L5.11 6.23C4.87 6.23 4.68 6.42 4.68 6.66C4.68 6.9 4.87 7.1 5.11 7.1Z'/><path class='f' d='M1.86 8.53C2.88 8.53 3.72 7.68 3.72 6.66C3.72 5.65 2.88 4.8 1.86 4.8C.84 4.8 0 5.65 0 6.66C0 7.68 .84 8.53 1.86 8.53ZM1.86 7.75C1.27 7.75 .78 7.25 .78 6.66C.78 6.08 1.27 5.58 1.86 5.58C2.45 5.58 2.94 6.08 2.94 6.66C2.94 7.25 2.45 7.75 1.86 7.75Z'/><path class='f' d='M5.11 2.3L9.24 2.3C9.49 2.3 9.68 2.1 9.68 1.86C9.68 1.62 9.49 1.42 9.24 1.42L5.11 1.42C4.87 1.42 4.68 1.62 4.68 1.86C4.68 2.09 4.87 2.3 5.11 2.3Z'/><path class='f' d='M1.86 3.72C2.88 3.72 3.72 2.87 3.72 1.86C3.72 .84 2.88 0 1.86 0C.84 0 0 .84 0 1.86C0 2.87 .84 3.72 1.86 3.72ZM1.64 2.86C1.54 2.86 1.47 2.81 1.41 2.74L.94 2.18C.9 2.12 .88 2.07 .88 2C.88 1.87 .98 1.76 1.11 1.76C1.2 1.76 1.25 1.8 1.31 1.87L1.63 2.26L2.37 1.08C2.42 .99 2.5 .94 2.59 .94C2.72 .94 2.83 1.04 2.83 1.17C2.83 1.23 2.81 1.28 2.77 1.35L1.88 2.73C1.82 2.81 1.73 2.86 1.64 2.86Z'/>"],
  'xmark 10 medium':[7.86,7.86,"<path class='f' d='M6.93 .15L.15 6.93C-.05 7.14-.05 7.5 .15 7.7C.37 7.91 .73 7.91 .93 7.71L7.71 .93C7.91 .72 7.92 .37 7.7 .16C7.49-.05 7.14-.05 6.93 .15ZM7.71 6.93L.93 .15C.72-.05 .36-.05 .15 .16C-.05 .37-.05 .73 .15 .93L6.93 7.71C7.14 7.91 7.49 7.91 7.7 7.7C7.91 7.49 7.91 7.14 7.71 6.93Z'/>"],
  'line.3.horizontal.decrease.circle 15 regular':[14.94,14.94,"<path class='f' d='M7.47 14.94C11.59 14.94 14.94 11.59 14.94 7.47C14.94 3.35 11.59 0 7.47 0C3.35 0 0 3.35 0 7.47C0 11.59 3.35 14.94 7.47 14.94ZM7.47 13.7C4.03 13.7 1.25 10.91 1.25 7.47C1.25 4.03 4.03 1.25 7.47 1.25C10.91 1.25 13.7 4.03 13.7 7.47C13.7 10.91 10.91 13.7 7.47 13.7Z'/><path class='f' d='M3.49 6.03L11.47 6.03C11.79 6.03 12.03 5.82 12.03 5.51C12.03 5.2 11.79 5 11.47 5L3.49 5C3.16 5 2.93 5.2 2.93 5.51C2.93 5.82 3.16 6.03 3.49 6.03ZM4.57 8.45L10.39 8.45C10.71 8.45 10.94 8.25 10.94 7.93C10.94 7.62 10.71 7.42 10.39 7.42L4.57 7.42C4.24 7.42 4.01 7.62 4.01 7.93C4.01 8.25 4.24 8.45 4.57 8.45ZM5.7 10.88L9.25 10.88C9.57 10.88 9.81 10.67 9.81 10.36C9.81 10.06 9.57 9.85 9.25 9.85L5.7 9.85C5.38 9.85 5.15 10.06 5.15 10.36C5.15 10.67 5.38 10.88 5.7 10.88Z'/>"],
  'line.3.horizontal.decrease.circle.fill 15 regular':[14.94,14.94,"<mask id='sf-s16-1' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M3.37 5.97C3.03 5.97 2.79 5.76 2.79 5.43C2.79 5.11 3.03 4.9 3.37 4.9L11.6 4.9C11.93 4.9 12.18 5.11 12.18 5.43C12.18 5.76 11.93 5.97 11.6 5.97ZM4.49 8.47C4.15 8.47 3.91 8.26 3.91 7.93C3.91 7.61 4.15 7.4 4.49 7.4L10.48 7.4C10.82 7.4 11.05 7.61 11.05 7.93C11.05 8.26 10.82 8.47 10.48 8.47ZM5.65 10.98C5.32 10.98 5.08 10.76 5.08 10.44C5.08 10.12 5.32 9.91 5.65 9.91L9.31 9.91C9.65 9.91 9.89 10.12 9.89 10.44C9.89 10.76 9.65 10.98 9.31 10.98Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s16-1)'><path class='f' d='M7.47 14.94C11.59 14.94 14.94 11.59 14.94 7.47C14.94 3.35 11.59 0 7.47 0C3.35 0 0 3.35 0 7.47C0 11.59 3.35 14.94 7.47 14.94Z'/></g>"],
  'xmark.circle.fill 12 regular':[11.95,11.95,"<mask id='sf-s17-1' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M4.27 8.38L8.38 4.27C8.48 4.17 8.53 4.05 8.53 3.92C8.53 3.66 8.31 3.45 8.04 3.45C7.91 3.45 7.8 3.49 7.71 3.59L3.57 7.69C3.49 7.79 3.43 7.9 3.43 8.04C3.43 8.31 3.65 8.53 3.92 8.53C4.06 8.53 4.18 8.47 4.27 8.38ZM7.69 8.38C7.79 8.47 7.9 8.53 8.04 8.53C8.31 8.53 8.53 8.31 8.53 8.04C8.53 7.9 8.48 7.79 8.38 7.69L4.26 3.59C4.17 3.49 4.05 3.45 3.92 3.45C3.65 3.45 3.43 3.66 3.43 3.92C3.43 4.05 3.49 4.17 3.57 4.27Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s17-1)'><path class='f' d='M5.98 11.95C9.28 11.95 11.95 9.27 11.95 5.98C11.95 2.68 9.28 0 5.98 0C2.68 0 0 2.68 0 5.98C0 9.27 2.68 11.95 5.98 11.95Z'/></g>"],
  'rectangle.stack.badge.plus 13 medium':[17.23,16.11,"<mask id='sf-s18-7' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M3.27 14.03C3 14.03 2.83 13.86 2.83 13.6L2.83 12.4L1.63 12.4C1.37 12.4 1.19 12.22 1.19 11.96C1.19 11.7 1.37 11.53 1.63 11.53L2.83 11.53L2.83 10.33C2.83 10.07 3 9.89 3.27 9.89C3.53 9.89 3.7 10.07 3.7 10.33L3.7 11.53L4.9 11.53C5.16 11.53 5.33 11.7 5.33 11.96C5.33 12.22 5.16 12.4 4.9 12.4L3.7 12.4L3.7 13.6C3.7 13.86 3.53 14.03 3.27 14.03Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s18-7)'><mask id='sf-s18-5' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M3.27 16.13C5.54 16.13 7.43 14.23 7.43 11.96C7.43 9.68 5.55 7.8 3.27 7.8C.98 7.8-.9 9.68-.9 11.96C-.9 14.25 .98 16.13 3.27 16.13Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s18-5)'><mask id='sf-s18-3' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M4.73 15.41L13.97 15.41C15.91 15.41 17.08 14.25 17.08 12.31L17.08 5.79C17.08 3.86 15.91 2.7 13.97 2.7L4.73 2.7C2.78 2.7 1.61 3.86 1.61 5.79L1.61 12.31C1.61 14.25 2.78 15.41 4.73 15.41Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s18-3)'><mask id='sf-s18-1' maskUnits='userSpaceOnUse' x='-2' y='-2' width='99' height='99'><rect x='-2' y='-2' width='99' height='99' style='fill:#fff;stroke:none'/><path d='M5.3 11.07L13.39 11.07C14.68 11.07 15.55 10.22 15.55 8.93L15.55 3C15.55 1.71 14.68 .86 13.39 .86L5.3 .86C4.01 .86 3.15 1.71 3.15 3L3.15 8.93C3.15 10.22 4.01 11.07 5.3 11.07Z' style='fill:#000;stroke:none'/></mask><g mask='url(#sf-s18-1)'><path class='f' d='M6.25 6.38L12.44 6.38C13.02 6.38 13.37 6.04 13.37 5.47L13.37 .92C13.37 .34 13.02 0 12.44 0L6.25 0C5.67 0 5.33 .34 5.33 .92L5.33 5.47C5.33 6.04 5.67 6.38 6.25 6.38Z'/></g><path class='f' d='M5.24 10.18L13.45 10.18C14.22 10.18 14.66 9.74 14.66 8.99L14.66 2.94C14.66 2.18 14.22 1.74 13.45 1.74L5.24 1.74C4.48 1.74 4.03 2.18 4.03 2.94L4.03 8.99C4.03 9.74 4.48 10.18 5.24 10.18Z'/></g><path class='f' d='M4.73 14.37L13.97 14.37C15.34 14.37 16.05 13.67 16.05 12.31L16.05 5.79C16.05 4.44 15.34 3.73 13.97 3.73L4.73 3.73C3.35 3.73 2.65 4.43 2.65 5.79L2.65 12.31C2.65 13.67 3.35 14.37 4.73 14.37ZM4.8 13.13C4.21 13.13 3.89 12.82 3.89 12.2L3.89 5.89C3.89 5.28 4.21 4.97 4.8 4.97L13.9 4.97C14.48 4.97 14.81 5.28 14.81 5.89L14.81 12.2C14.81 12.82 14.48 13.13 13.9 13.13Z'/></g><path class='f' d='M3.27 15.23C5.04 15.23 6.53 13.74 6.53 11.96C6.53 10.17 5.05 8.7 3.27 8.7C1.48 8.7 0 10.17 0 11.96C0 13.75 1.48 15.23 3.27 15.23Z'/></g>"],
  'sparkles 11 semibold':[10.21,12.42,"<path class='f' d='M4.72 2.66C4.8 2.66 4.85 2.61 4.87 2.54C5.01 1.67 5 1.65 5.93 1.48C6.01 1.46 6.06 1.41 6.06 1.33C6.06 1.25 6 1.2 5.93 1.19C5 1.04 5.01 1.01 4.87 .13C4.85 .05 4.8 0 4.72 0C4.65 0 4.6 .05 4.58 .13C4.44 .99 4.45 1.02 3.52 1.19C3.44 1.2 3.39 1.25 3.39 1.33C3.39 1.41 3.44 1.46 3.53 1.48C4.44 1.64 4.43 1.67 4.58 2.53C4.6 2.61 4.65 2.66 4.72 2.66Z'/><path class='f' d='M2.12 6.46C2.24 6.46 2.32 6.37 2.34 6.26C2.53 4.85 2.56 4.84 4.04 4.56C4.15 4.54 4.24 4.46 4.24 4.35C4.24 4.23 4.15 4.14 4.04 4.13C2.57 3.92 2.52 3.88 2.34 2.43C2.32 2.31 2.24 2.23 2.12 2.23C2 2.23 1.92 2.31 1.9 2.44C1.73 3.85 1.67 3.85 .19 4.13C.08 4.15 0 4.23 0 4.35C0 4.47 .08 4.54 .22 4.56C1.67 4.79 1.73 4.83 1.9 6.25C1.92 6.37 2 6.46 2.12 6.46Z'/><path class='f' d='M5.89 12.42C6.07 12.42 6.22 12.29 6.25 12.1C6.64 9.21 7.04 8.78 9.87 8.46C10.07 8.44 10.21 8.29 10.21 8.11C10.21 7.92 10.07 7.77 9.87 7.74C7.04 7.4 6.66 7 6.25 4.11C6.21 3.92 6.07 3.79 5.89 3.79C5.7 3.79 5.56 3.92 5.53 4.11C5.14 7 4.74 7.43 1.91 7.74C1.71 7.77 1.57 7.91 1.57 8.11C1.57 8.29 1.71 8.44 1.9 8.46C4.73 8.84 5.1 9.21 5.53 12.1C5.56 12.29 5.71 12.42 5.89 12.42Z'/>"],
  'custom.globe.badge.plus 14 regular':[16.52,16.52,"<mask id='sf-gbp' maskUnits='userSpaceOnUse' x='0' y='0' width='18' height='18'><rect width='18' height='18' style='fill:#fff;stroke:none'/><circle cx='5.13' cy='13.05' r='4.644' style='fill:#000;stroke:none'/></mask><clipPath id='sf-gbc'><circle cx='9.63' cy='8.19' r='6.57'/></clipPath><g mask='url(#sf-gbp)' style='stroke-width:1.008'><circle cx='9.63' cy='8.19' r='6.57'/><g clip-path='url(#sf-gbc)'><path d='M3.06 8.19H16.2M9.63 1.62V14.76M3.454 4.248Q9.63 6.245 15.806 4.248M3.454 12.132Q9.63 10.135 15.806 12.132'/><ellipse cx='9.63' cy='8.19' rx='3.285' ry='6.57'/></g></g><mask id='sf-gbq' maskUnits='userSpaceOnUse' x='0' y='0' width='18' height='18'><rect width='18' height='18' style='fill:#fff;stroke:none'/><path d='M3.294 13.05H6.966M5.13 11.214V14.886' style='fill:none;stroke:#000;stroke-width:1;stroke-linecap:round'/></mask><circle class='f' cx='5.13' cy='13.05' r='3.672' mask='url(#sf-gbq)'/>",18]
};
function sfIcon(id,scale){
  var g=SF[id],k=scale||1,v=g[3]?'0 0 '+g[3]+' '+g[3]:'0 0 '+g[0]+' '+g[1],w=document.createElement('span');
  w.innerHTML='<svg width="'+(g[0]*k)+'" height="'+(g[1]*k)+'" viewBox="'+v+'" aria-hidden="true" data-sf="'+id+'">'+g[2]+'</svg>';
  return w.firstChild;
}
// The symbols by their role in the sidebar (DeckSidebarSymbols' names).
var SYM={newTab:'plus 13 medium',commandPalette:'command 13 medium',activity:'eye 13 medium',sidebarToggle:'sidebar.left 13 medium',
  thisMac:'laptopcomputer 10.5 semibold',remoteHost:'globe 10.5 semibold',hostFold:'chevron.right 9 bold',hostNewSession:'rectangle.stack.badge.plus 11.5 medium',
  hostMenu:'ellipsis 13 regular',sessionNewTab:'plus.circle 13 regular',sessionFold:'chevron.right 11 semibold',pinnedHeader:'pin.fill 9 regular',
  rowPin:'pin.fill 8.5 regular',todo:'checklist 8.5 semibold',close:'xmark 10 medium',draft:'sparkles 11 semibold',
  filter:'line.3.horizontal.decrease.circle 15 regular',filterOn:'line.3.horizontal.decrease.circle.fill 15 regular',clearFilter:'xmark.circle.fill 12 regular',
  newSession:'rectangle.stack.badge.plus 13 medium',addRemoteHost:'custom.globe.badge.plus 14 regular'};
function sym(role,scale){return sfIcon(SYM[role],scale);}
function ibtn(glyph,size,tip,keys,cls){var b=el('button','dw-ibtn'+(cls?' '+cls:''));b.type='button';b.appendChild(SYM[glyph]?sym(glyph):svg(glyph,size||13));if(tip)setTip(b,tip,keys);return b;}
// DeckShortcutTip: the title and its keys, as the button's tooltip (a browser draws it).
function setTip(node,tip,keys){var t=T(tip);node.setAttribute('aria-label',t);
  // Over 48 characters or several lines: the browser's own tooltip, as Deck falls back to `.help`.
  if(t.length>48||t.indexOf('\n')>=0){node.title=keys?t+' ('+keys+')':t;node.removeAttribute('data-tip');return;}
  node.removeAttribute('title');node.setAttribute('data-tip',t);if(keys)node.setAttribute('data-keys',keys);else node.removeAttribute('data-keys');}

// What the browser keeps of Deck's view: the sidebar, its width, Activity, pins (Deck keeps them
// in its own defaults on the Mac; here per browser).
var LS={get:function(k,d){try{var v=localStorage.getItem(k);return v==null?d:JSON.parse(v);}catch(_e){return d;}},
  set:function(k,v){try{localStorage.setItem(k,JSON.stringify(v));}catch(_e){P.log('deck:ls',_e);}}};
var ui={phone:false,side:LS.get('fugue.deck.sidebar',true),width:LS.get('fugue.deck.sidebarWidth',264),activity:LS.get('fugue.deck.activity',false),
  pins:LS.get('fugue.deck.pins',[]),filter:'',filterOpen:false,collapsed:{},renaming:null,pending:[],pendSeq:0,toastT:0};
var sideEl,bandEl,sfootEl,filterEl,filterInput,eyeBtn,eyeDot,sideToggle,bodyEl,heroEl,heroHead,toastEl,mainEl,inspEl;

// A thread's key: its host, session and tab (Deck: `host::session::window`).
function tkey(x){return (x.s.host||'local')+'::'+x.s.id+'::'+x.tab.id;}
function pinned(x){return ui.pins.indexOf(tkey(x))>=0;}
function dots(){var d=el('span','dw-dots');d.appendChild(el('i'));d.appendChild(el('i'));d.appendChild(el('i'));d.setAttribute('aria-label',T('Working'));return d;}
// A tab's program tile (DeckProgramTileView): the server's tile of its program, light or dark as
// Deck mode is (the page's terminal theme may be the other one).
function dark(){return document.documentElement.getAttribute('data-appearance')==='dark';}
function tileURL(icon){return P.iconURL(icon||'terminal').replace(/-[ld]\.png$/,dark()?'-d.png':'-l.png');}
function tile(icon){var w=el('span','dw-tile'),i=document.createElement('img');i.alt='';i.width=22;i.height=22;i.src=tileURL(icon);w.setAttribute('data-icon',icon||'terminal');w.appendChild(i);return w;}
// Activity's rows show the agent's own tile (DeckAgentIconView .tile, DeckAgentIconRenderer): a
// square face in the brand's colours with its mark, from the server's glyph; else Deck's terminal
// tile. [top, middle, bottom, mark, dark rim light, mark's gradients, drawn as is].
var BRANDS={claude:['#DF8F71','#D46E48','#CE6842','#fff'],codex:['#F9F9F9','#F6F6F6','#F0F0F0','#1C1C1C',1],trae:['#2E3331','#0C0E0D','#080909','#32F08C',1],
  antigravity:['#FAFBFB','#F8F8F7','#F2F2F1','#8C896B',0,'linear-gradient(to right,rgba(87,162,125,.6),rgba(127,127,144,0) 50%,rgba(185,102,67,.6)),linear-gradient(to top,#4282F6,#5A83CB 45%,#8A8C66 72%,#CB942C)'],
  grok:['#363636','#000','#000','#fff',1],cursor:['#F9F9F7','#F6F6F2','#F0F0EC','#474740',0,0,1],
  gemini:['#FAFAFA','#F8F8F8','#F2F2F2','#787294',0,'linear-gradient(to top,#45B07F,rgba(69,176,127,0) 42%,rgba(216,80,79,0) 58%,#D8504F),linear-gradient(to right,#F2C25A,#8A6FB0 50%,#4688F4)']};
function agentTile(icon){
  var b=BRANDS[icon],d=dark(),w=el('span','dw-atile');w.setAttribute('data-brand',b?icon:'terminal');
  // The frame at 20 pt: the base and its rim, the face's gradient, its shine (not the terminal's)
  // and its line, as renderTileImage / terminalTileImage draw them.
  var k=(b?icon:'terminal')+(d?'d':'l'),ins=d?.65*20/24:.75,o=.625,fo=o+ins,fs=20-2*fo,fr=Math.max(2,4.5-ins*.75);
  var rim=d?(b?(b[4]?'rgba(255,255,255,.16)':'rgba(0,0,0,.55)'):'rgba(255,255,255,.14)'):'#C7C8CB';
  var stops=b?[[0,b[2]],[.55,b[1]],[1,b[0]]]:[[0,'#585B5E'],[.48,'#2B2E32'],[1,'#272A2E']];
  var face='x="'+fo+'" y="'+fo+'" width="'+fs+'" height="'+fs+'" rx="'+fr+'"';
  w.innerHTML='<svg width="20" height="20" viewBox="0 0 20 20" aria-hidden="true"><defs><linearGradient id="dat-'+k+'" x1="0" y1="1" x2="0" y2="0">'+
    stops.map(function(t){return '<stop offset="'+t[0]+'" style="stop-color:'+t[1]+'"/>';}).join('')+'</linearGradient>'+
    '<linearGradient id="das-'+k+'" x1="0" y1="0" x2="0" y2="1"><stop offset="0" style="stop-color:#fff;stop-opacity:'+(d?.08:.18)+'"/><stop offset=".5" style="stop-color:#fff;stop-opacity:0"/><stop offset=".5" style="stop-color:#fff;stop-opacity:0"/></linearGradient></defs>'+
    '<rect x="'+o+'" y="'+o+'" width="18.75" height="18.75" rx="4.5" style="fill:'+(d?'#1A1E21':'#fff')+';stroke:'+rim+';stroke-width:.583;filter:drop-shadow(0 .375px .375px rgba(0,0,0,'+(d?.34:.14)+'))"/>'+
    '<rect '+face+' style="fill:url(#dat-'+k+');stroke:none"/>'+(b?'<rect '+face+' style="fill:url(#das-'+k+');stroke:rgba(255,255,255,'+(d?.18:.72)+');stroke-width:.5"/>':'')+
    (b?'':'<path d="M5.5 7.24L8.97 10 5.5 12.76M10 12.76h4.3" style="fill:none;stroke:#7BE78D;stroke-width:1.9"/>')+'</svg>';
  if(!b)return w;
  // The mark fitted in a box 58 % × 52 % of the tile (TRAE's is wider than tall).
  var g=el('u'),side=icon==='trae'?11.6:10.4;g.style.cssText='width:'+side+'px;height:'+side+'px;margin:'+(-side/2)+'px 0 0 '+(-side/2)+'px';
  if(b[6]){var im=document.createElement('img');im.alt='';im.src=P.iconURL(icon,true);g.appendChild(im);}
  else{var url='url('+P.iconURL(icon,true)+') center/contain no-repeat';g.style.webkitMask=g.style.mask=url;g.style.background=b[5]?b[5]+','+b[3]:b[3];}
  w.appendChild(g);return w;
}

function hostOf(id){var hs=(P.tree()||{}).hosts||[];for(var i=0;i<hs.length;i++)if(hs[i].id===id)return hs[i];return null;}
function sessionById(id){var ss=(P.tree()||{}).sessions||[];for(var i=0;i<ss.length;i++)if(ss[i].id===id)return ss[i];return null;}
function pendingTab(id){for(var i=0;i<ui.pending.length;i++)if(ui.pending[i].id===id)return ui.pending[i];return null;}
function toast(text,warn,ms){
  if(!toastEl)return;toastEl.textContent='';toastEl.className='dw-toast show'+(warn?' warn':'');
  toastEl.appendChild(svg(warn?'warn':'checkfill',13));toastEl.appendChild(el('span',null,text));
  clearTimeout(ui.toastT);ui.toastT=setTimeout(function(){toastEl.classList.remove('show');},ms||2200);
}
// On a phone only when asked for (force): the keyboard comes up with the focus.
function focusComposer(force){if(on&&ta&&(!ui.phone||force))try{ta.focus({preventScroll:true});}catch(_e){P.log('deck:focus',_e);}}
// The SF Symbols of DeckSidebarMenus' items, as the page's menus draw them (the menuIcons set).
var MENU_SF={'speaker.slash':'mute','speaker.wave.2':'sound','link':'link','arrow.up.square':'up','arrow.down.square':'down','rectangle.stack.badge.plus':'stack','macwindow':'menubar','pin':'pin','pin.slash':'unpin','doc.on.doc':'copy','xmark':'xmark','pencil':'pencil','arrow.clockwise':'again','trash':'trash','plus':'plus','laptopcomputer':'laptop','globe':'globe','custom.globe.badge.plus':'globePlus'};
// The page's menus (index.html's showMenu), giving the focus back to the composer after a choice.
function menu(items,x,y,title){
  // On a phone: the page's action sheet; an item that only names the ones after it heads them.
  if(ui.phone){var list=[],head=null;items.forEach(function(it){if(!it||it.hidden)return;if(it!=='-'&&it.disabled&&!it.run&&!it.submenu){head=it.label;return;}
      if(it==='-'&&(!list.length||list[list.length-1]==='-'))return;if(head&&it!=='-'){it=Object.assign({},it,{sec:head});head=null;}list.push(it);});
    pmShow(title||'',list);return;}
  function wrap(list){var any=list.some(function(it){return it&&it.ic;});return list.map(function(it){
    if(!it||it==='-')return it;var c=Object.assign({},it);
    if(any){c.icon=c.ic?G._wbPalette.menuIcons.svg(MENU_SF[c.ic]):el('span','mk-ic');if(c.ic)c.icon.setAttribute('data-sf',c.ic);}
    if(c.submenu)c.submenu=wrap(c.submenu);
    if(c.run){var run=c.run;c.run=function(){run();setTimeout(function(){var f=document.activeElement;if(!f||f===document.body||f.classList.contains('xterm-helper-textarea'))focusComposer();},0);};}
    return c;});}
  P.menu(wrap(items),x,y);
}

function build(){
  if(root)return;
  var st=el('style');st.id='deck-css';st.textContent=DECK_CSS+'\n'+C.css+'\n'+UI_CSS.join('\n');document.head.appendChild(st);
  root=el('div');root.id='deck';root.hidden=true;
  // The sidebar: the band's buttons, the threads, the footer.
  sideEl=el('nav','dw-side');bandEl=el('div','dw-band');
  var plus=ibtn('newTab',0,'New Tab','⌘T'),cmd=ibtn('commandPalette',0,'Command Palette','⌘K');eyeBtn=ibtn('activity',0,'Show Activity','⌘.');
  // Deck's dot on the eye: a report not seen yet, while the list is by session (DeckUnseenEyeDot).
  eyeDot=el('span','dw-unseen dw-udot');eyeDot.hidden=true;eyeBtn.appendChild(eyeDot);
  [[plus,24],[cmd,54.25],[eyeBtn,84.25]].forEach(function(b){b[0].style.right=(b[1]-15)+'px';bandEl.appendChild(b[0]);});
  plus.addEventListener('click',function(){newDraft();});cmd.addEventListener('click',function(){togglePalette();});eyeBtn.addEventListener('click',toggleActivity);
  listEl=el('div','dw-list');listEl.classList.add('dw-scrollbarless');sideHand=C.hand(listEl);
  sfootEl=el('div','dw-sfoot');filterEl=el('div','dw-filter');var fb=ibtn('filter',0,'Filter');filterInput=el('input');filterInput.placeholder=T('Filter');
  var clr=el('button','clr');clr.type='button';clr.appendChild(sym('clearFilter'));setTip(clr,'Clear Filter');
  filterEl.appendChild(fb);filterEl.appendChild(filterInput);filterEl.appendChild(clr);
  var ns=ibtn('newSession',0,'Create a New Session','⇧⌘N'),gp=ibtn('addRemoteHost',0,'Connect to a Remote Fugue Server','⌘⇧K','gp');
  sfootEl.appendChild(filterEl);sfootEl.appendChild(el('span','sp'));sfootEl.appendChild(ns);sfootEl.appendChild(gp);
  sideEl.appendChild(bandEl);sideEl.appendChild(listEl);sideEl.appendChild(sfootEl);
  var rsz=el('div','dw-rsz');
  // The conversation column.
  mainEl=el('div','dw-main');headEl=el('div','dw-head');bodyEl=el('div','dw-body');scrollEl=el('div','dw-scroll');colEl=el('div','dw-col');scrollEl.appendChild(colEl);
  heroEl=el('div','dw-hero');heroHead=el('div');heroEl.appendChild(heroHead);bodyEl.appendChild(scrollEl);bodyEl.appendChild(heroEl);
  buildFoot();
  mainEl.appendChild(headEl);mainEl.appendChild(bodyEl);mainEl.appendChild(footEl);
  installDrop();
  inspEl=el('aside','dw-insp');inspEl.hidden=true;
  toastEl=el('div','dw-toast');
  sideToggle=el('div','dw-chrome');var stb=ibtn('sidebarToggle',0,'Collapse the Sidebar','⌘B');sideToggle.appendChild(stb);stb.addEventListener('click',toggleSidebar);
  root.appendChild(sideEl);root.appendChild(rsz);root.appendChild(mainEl);root.appendChild(inspEl);root.appendChild(sideToggle);root.appendChild(toastEl);
  document.body.appendChild(root);
  installTips();
  applySide();
  // The tiles follow Deck mode's appearance.
  if(typeof MutationObserver==='function')new MutationObserver(function(){lastSideKey='';if(on){renderSide();renderHead();}}).observe(document.documentElement,{attributes:true,attributeFilter:['data-appearance']});
  // Sidebar events: rows, their close button, headers, menus.
  listEl.addEventListener('click',sideClick);
  // The row a finger rests on is read before its tap opens it.
  C.early(listEl,function(e){var n=e.target.closest&&e.target.closest('[data-pane]'),pane=n&&n.getAttribute('data-pane');if(pane&&!pendingTab(pane)&&(pane!==cur||convHidden()))fetchT(pane,true);});
  listEl.addEventListener('pointerdown',dragDown);
  listEl.addEventListener('dblclick',sideDouble);
  listEl.addEventListener('contextmenu',sideMenu);
  bandEl.addEventListener('contextmenu',function(e){e.preventDefault();menu(backgroundMenu(),e.clientX,e.clientY);});
  sfootEl.addEventListener('contextmenu',function(e){e.preventDefault();menu(backgroundMenu(),e.clientX,e.clientY);});
  fb.addEventListener('click',function(){ui.filterOpen=!ui.filterOpen||!!ui.filter;syncFilter();if(ui.filterOpen)filterInput.focus();});
  filterEl.addEventListener('mouseenter',function(){if(!ui.filterOpen){ui.filterOpen=true;syncFilter();}});
  filterEl.addEventListener('mouseleave',function(){if(!ui.filter&&document.activeElement!==filterInput){ui.filterOpen=false;syncFilter();}});
  filterInput.addEventListener('blur',function(){if(!ui.filter){ui.filterOpen=false;syncFilter();}});
  filterInput.addEventListener('input',function(){ui.filter=filterInput.value;syncFilter();renderSide();});
  filterInput.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Escape'){e.preventDefault();clearFilter();focusComposer();}});
  clr.addEventListener('mousedown',function(e){e.preventDefault();});clr.addEventListener('click',function(){clearFilter();});
  ns.addEventListener('click',function(e){var hs=(P.tree()||{}).hosts||[];if(hs.length)menu(hostChoices(),e.clientX,e.clientY);else newSession(null);});
  gp.addEventListener('click',function(){openPalettePage({id:'addRemoteHost'});});
  rsz.addEventListener('pointerdown',resizeSide);
  headEl.addEventListener('dblclick',function(e){if(!e.target.closest('.dw-hact'))renameCurrent();});
  // The terminals stay on the page, hidden: one taking the focus (the page focuses its pane after
  // a menu, a refresh) gives it back to where it was in Deck, else the composer.
  var lastIn=null;
  document.addEventListener('focusin',function(e){
    if(!on)return;var t=e.target;
    if(root.contains(t)){lastIn=t;return;}
    if(t&&t.classList&&t.classList.contains('xterm-helper-textarea')&&ui.phone){t.blur();return;}
    if(t&&t.classList&&t.classList.contains('xterm-helper-textarea'))setTimeout(function(){if(!on)return;if(lastIn&&lastIn.isConnected)try{lastIn.focus({preventScroll:true});}catch(_e){P.log('deck:refocus',_e);}else focusComposer();},0);
  });
  // Links in the conversation: a click opens the side panel, ⌘-click the browser, a right-click
  // the link's menu (DeckLinkClick, DeckLinkMenu).
  colEl.addEventListener('click',linkClick,true);
  colEl.addEventListener('contextmenu',linkMenu,true);
  // 引用 and 复制 keep the text selected in the conversation (引用 quotes only that part).
  colEl.addEventListener('mousedown',function(e){if(e.target.closest&&e.target.closest('.dw-act'))e.preventDefault();});
  // A window made phone-size shows Deck's phone layout; back at desktop size, the desktop's (the thread kept).
  buildPhone();
  window.addEventListener('resize',function(){if(on)phoneSync(false);});
}
function applySide(){
  root.classList.toggle('noside',!ui.side);root.style.setProperty('--d-sw',Math.max(220,Math.min(360,ui.width))+'px');
  var b=sideToggle.firstChild;setTip(b,ui.side?'Collapse the Sidebar':'Expand the Sidebar','⌘B');
  eyeBtn.classList.toggle('on',ui.activity);setTip(eyeBtn,ui.activity?'Hide Activity':'Show Activity','⌘.');
}
function toggleSidebar(){ui.side=!ui.side;LS.set('fugue.deck.sidebar',ui.side);applySide();headEl._k=null;renderHead();}
function toggleActivity(){ui.activity=!ui.activity;if(!ui.side){ui.side=true;LS.set('fugue.deck.sidebar',true);}LS.set('fugue.deck.activity',ui.activity);applySide();renderSide();}
// An edge dragged to resize (the sidebar's, the side panel's): the pointer is captured by the edge
// and a shield covers the page, so a page shown in the side panel (an iframe takes the mouse's
// events from the page under it) or anything else under the pointer cannot stop the drag; one
// change a frame.
function dragEdge(e,move,done){
  if(e.button!==0)return;e.preventDefault();
  var bar=e.currentTarget,id=e.pointerId,x0=e.clientX,x=x0,raf=0,shield=el('div','dw-shield');
  try{bar.setPointerCapture(id);}catch(_e){}
  root.appendChild(shield);bar.classList.add('drag');
  function frame(){raf=0;move(x-x0);}
  function mv(ev){if(ev.pointerId!==id)return;x=ev.clientX;if(!raf)raf=requestAnimationFrame(frame);}
  function up(ev){if(ev.pointerId!==id)return;bar.removeEventListener('pointermove',mv);bar.removeEventListener('pointerup',up);bar.removeEventListener('pointercancel',up);
    if(raf){cancelAnimationFrame(raf);frame();}shield.remove();bar.classList.remove('drag');try{bar.releasePointerCapture(id);}catch(_e){}done();}
  bar.addEventListener('pointermove',mv);bar.addEventListener('pointerup',up);bar.addEventListener('pointercancel',up);
}
function resizeSide(e){
  var w0=ui.width;
  dragEdge(e,function(dx){ui.width=Math.max(220,Math.min(360,w0+dx));applySide();},function(){LS.set('fugue.deck.sidebarWidth',ui.width);});
}
function syncFilter(){
  var open=ui.filterOpen||!!ui.filter;filterEl.classList.toggle('open',open);filterEl.classList.toggle('active',!!ui.filter);
  filterEl.firstChild.replaceWith(ibtn(ui.filter?'filterOn':'filter',0,'Filter'));
  filterEl.firstChild.addEventListener('click',function(){ui.filterOpen=true;syncFilter();filterInput.focus();});
}
function clearFilter(){ui.filter='';filterInput.value='';ui.filterOpen=false;syncFilter();renderSide();}

// ── The sidebar's rows (DeckSidebarView): pins, then each host's sessions and their agent tabs ──
function matches(x,q){var p=x.p;return [x.title,p.title,p.path,dirName(p.path)].some(function(v){return String(v||'').toLowerCase().indexOf(q)>=0;});}
function sessionMatches(s,q){return [s.name,s.cwd,s.host&&(hostOf(s.host)||{}).name].some(function(v){return String(v||'').toLowerCase().indexOf(q)>=0;});}
function renderSide(){
  if(!listEl)return;
  // Not under a dragged tab: drawn once it lands.
  if(dg&&dg.on&&!dg.drawing){dg.render=true;return;}
  var t=P.tree(),all=threads(t),hosts=(t&&t.hosts)||[];
  var key=JSON.stringify([cur,ui.activity,ui.filter,ui.pins,ui.collapsed,ui.renaming,ui.pending,hosts.map(function(h){return [h.id,h.name,h.state,h.reason,h.attempt];}),
    (t&&t.sessions||[]).map(function(s){return [s.id,s.name,s.host];}),
    all.map(function(x){var p=x.p;return [x.s.id,x.tab.id,x.title,x.tab.labelled,x.tab.muted,x.tab.panes.length,p.id,p.icon,p.path,p.working,p.unseen,p.activity,ui.activity&&p.since,p.message,p.todos&&[p.todos.done,p.todos.total]];}),
    (ui.activity||ui.phone)&&Math.floor(Date.now()/60000),dark(),ui.phone&&[ph.screen,cur]]);
  if(eyeDot)eyeDot.hidden=ui.activity||!all.some(function(x){return x.p.unseen&&x.p.id!==cur;});
  if(ph.actDot)ph.actDot.hidden=!all.some(function(x){return x.p.unseen&&!(ph.screen==='thread'&&x.p.id===cur);});
  if(key===lastSideKey)return;
  // Not under the finger that scrolls it, nor while it glides, unless the reader asked: once it rests.
  if(lastSideKey&&sideHand.moving()){sideHand.settled(renderSide);return;}
  lastSideKey=key;
  var keepFocus=document.activeElement&&listEl.contains(document.activeElement)&&document.activeElement.classList.contains('dw-rename');
  if(keepFocus)return;
  var into=el('div');
  if(ui.activity){renderActivity(all,into);merge(listEl,into);return;}
  var q=ui.filter.trim().toLowerCase(),shown=0;
  if(!q){
    var pins=all.filter(pinned);
    if(pins.length){var ps=el('div','dw-sec dw-pins'),pnh=el('div','dw-pinhead');pnh.appendChild(sym('pinnedHeader'));pnh.appendChild(el('span',null,T('Pinned')));ps.appendChild(pnh);
      pins.forEach(function(x){ps.appendChild(rowEl(x));});into.appendChild(ps);}
  }
  var sections=[{host:null}].concat(hosts.map(function(h){return {host:h.id,h:h};}));
  sections.forEach(function(sec){
    var sk=(sec.host||'local'),sessions=(t&&t.sessions||[]).filter(function(s){return (s.host||null)===sec.host;});
    var box=el('div','dw-sec');sec.sessions=sessions.length;
    if(hosts.length){box.appendChild(hostHead(sec,!!ui.collapsed['host::'+sk]));if(ui.collapsed['host::'+sk]){into.appendChild(box);return;}}
    if(sec.h&&sec.h.state&&sec.h.state!=='connected')box.appendChild(hostOff(sec.h,function(){reconnectHost(sec.h.id);}));
    sessions.forEach(function(s){
      var rows=all.filter(function(x){return x.s.id===s.id;}),drafts0=ui.pending.filter(function(d){return d.session===s.id;});
      if(q&&!sessionMatches(s,q))rows=rows.filter(function(x){return matches(x,q);}),drafts0=[];
      if(!rows.length&&!drafts0.length)return;
      var g=el('div','dw-group'),ck=sk+'::'+s.id,closed=!q&&!!ui.collapsed[ck];g.appendChild(groupHead(s,closed));
      if(!closed){rows.forEach(function(x){g.appendChild(rowEl(x));});drafts0.forEach(function(d){g.appendChild(draftRow(d));});}
      shown+=rows.length+drafts0.length;box.appendChild(g);
    });
    // Drafts of a new session (Deck's pending sessions) under their host.
    ui.pending.filter(function(d){return !d.session&&(d.host||null)===sec.host;}).forEach(function(d){
      var g=el('div','dw-group');g.appendChild(groupHead({id:'',name:d.sessionName||T('New Session'),host:d.host},false,true));g.appendChild(draftRow(d));box.appendChild(g);shown++;});
    into.appendChild(box);
  });
  if(q&&!shown)into.appendChild(el('div','dw-nomatch',T('No matching threads')));
  merge(listEl,into);
}
// The list drawn again: what reads the same stays the node it is, with its picture and its dots, and
// a row that changed takes the new words in place. Rebuilt whole on every change (an agent's title,
// its state), the list lost the row under a finger: a tap went nowhere, a finger scrolling it was
// taken for a long press and opened the row's menu, and the position put back ended the glide (iOS
// 26.3 Simulator, 2026-12-23).
var merge=G._wbList.merge;
function hostHead(sec,closed){
  var h=sec.h,state=h?(h.state==='connected'?'':h.state==='connecting'?' connecting':' offline'):'',sk=sec.host||'local';
  var row=el('div','dw-host'+state+(closed?' closed':''));row.setAttribute('data-host',sk);
  var ic=el('span','hi');ic.appendChild(sym(h?'remoteHost':'thisMac'));row.appendChild(ic);
  row.appendChild(el('span','hn',h?(h.name||h.id):T('This Mac')));
  // The fold chevron only for a host with sessions; New Session under the pointer while connected.
  var c=el('span','hc');c.appendChild(sym('hostFold'));if(!sec.sessions)c.hidden=true;row.appendChild(c);row.appendChild(el('span','sp'));
  if(!state){var ns=el('button','gb hs');ns.type='button';ns.appendChild(sym('hostNewSession'));ns.setAttribute('data-act','hostnew');setTip(ns,'Create a New Session');row.appendChild(ns);}
  if(h){var m=el('button','gb hm');m.type='button';m.appendChild(sym('hostMenu'));m.setAttribute('data-act','hostmenu');row.appendChild(m);}
  return row;
}
// A host that is not connected: why, in the words every other list has for it (_wbHosts.status; under
// "Connecting…" on the button, that it is not yet), and Reconnect.
function hostOff(h,again){
  var off=el('div','dw-hostoff');off.appendChild(el('div',null,h.state==='connecting'?T('Not connected to the server yet'):G._wbHosts.status(h)));
  var rb=el('button',null,T(h.state==='connecting'?'Connecting…':'Reconnect'));rb.type='button';rb.disabled=h.state==='connecting';
  rb.addEventListener('click',again);off.appendChild(rb);return off;
}
// Terminal mode's list on a phone has the same hosts (_wbHosts.rowsOf).
G._wbHostRows={head:hostHead,off:hostOff};
function groupHead(s,closed,draft){
  if(ui.phone)return G._wbList.head({id:s.id,name:s.name,host:s.host,closed:closed,draft:draft});
  var row=el('div','dw-ghead'+(closed?' closed':''));row.setAttribute('data-session',s.id);if(s.host)row.setAttribute('data-host',s.host);
  if(ui.renaming&&ui.renaming.kind==='session'&&ui.renaming.id===s.id)row.appendChild(renameField(s.name,'Session name',function(v){renameSession(s,v);}));
  else row.appendChild(el('span','gn',s.name));
  if(!draft){
    var add=el('button','gb');add.type='button';add.appendChild(sym('sessionNewTab'));add.setAttribute('data-act','newtab');setTip(add,'New Tab in This Session','⌘T');row.appendChild(add);
    var ch=el('button','gb chev');ch.type='button';ch.appendChild(sym('sessionFold'));ch.setAttribute('data-act','fold');setTip(ch,closed?'Expand This Session':'Collapse This Session');row.appendChild(ch);
  }
  return row;
}
function rowEl(x){
  if(ui.phone)return phRow(x);
  var p=x.p,row=el('div','dw-row'+(p.id===cur?' sel':''));row.setAttribute('data-pane',p.id);row.setAttribute('role','button');
  var tl=tile(p.icon);if(p.unseen&&p.id!==cur)tl.appendChild(el('span','dw-unseen'));row.appendChild(tl);
  if(ui.renaming&&!ui.renaming.head&&ui.renaming.kind==='tab'&&ui.renaming.id===x.tab.id){row.appendChild(renameField(x.tab.title||'','Conversation title',function(v){renameTab(x,v);}));return row;}
  var cap=el('span','dw-cap');cap.appendChild(document.createTextNode(x.title));
  var dir=titlePath(x);if(dir){cap.appendChild(document.createTextNode(' '));cap.appendChild(el('i',null,dir));}
  row.appendChild(cap);row.title=x.title+(p.path?'\n'+shortPath(p.path):'');
  if(pinned(x)){var pm=el('span','dw-pinmark');pm.appendChild(sym('rowPin'));row.appendChild(pm);}
  if(p.todos&&p.todos.total&&p.todos.done<p.todos.total){var td=el('span','dw-todo');td.appendChild(sym('todo'));td.appendChild(document.createTextNode(p.todos.done+'/'+p.todos.total));row.appendChild(td);}
  var tr=el('span','dw-trail');if(p.working)tr.appendChild(dots());
  var x0=el('button','dw-x');x0.type='button';x0.appendChild(sym('close'));x0.setAttribute('data-act','close');setTip(x0,'Close Tab');tr.appendChild(x0);
  row.appendChild(tr);
  return row;
}
// DeckSidebarView.terminalTitlePath: the folder (with `~`) after the title, unless the tab has a
// name of its own or the title already ends with it.
function titlePath(x){
  if(x.tab.labelled||!x.p.path)return '';
  var c=String(x.p.path).trim(),p=x.s.host?remoteHome(c):shortPath(c),t=String(x.title||'').trim();
  return t===p||t===c||(p.length>1&&t.slice(-p.length)===p)?'':p;
}
function remoteHome(c){var m=/^\/(?:home|Users)\/[^/]+(\/.*)?$/.exec(c);return m?'~'+(m[1]||''):c==='/root'||c.indexOf('/root/')===0?'~'+c.slice(5):c;}
// A new tab whose agent is not chosen yet (Deck's pending tab, "新建 Agent").
function draftRow(d){
  var row=el('div','dw-row draft'+(d.id===cur?' sel':''));row.setAttribute('data-pane',d.id);row.setAttribute('role','button');
  var tl=el('span','dw-tile');tl.appendChild(el('b'));tl.appendChild(sym('draft',.755));row.appendChild(tl);
  if(ui.renaming&&!ui.renaming.head&&ui.renaming.kind==='draft'&&ui.renaming.id===d.id){row.appendChild(renameField(d.title,'Tab name',function(v){d.title=v||d.title;d.named=!!v;ui.renaming=null;lastSideKey='';renderSide();renderHead();}));return row;}
  var cap=el('span','dw-cap');cap.appendChild(document.createTextNode(d.named?d.title:T('New Agent')));cap.appendChild(document.createTextNode(' '));
  cap.appendChild(el('i',null,T(d.launching?'Starting':'Choose an Agent')));row.appendChild(cap);
  var tr=el('span','dw-trail'),x0=el('button','dw-x');x0.type='button';x0.appendChild(sym('close'));x0.setAttribute('data-act','close');setTip(x0,'Close Tab');tr.appendChild(x0);row.appendChild(tr);
  return row;
}
// Activity (⌘.): the agents reporting, by state, newest first; muted tabs and idle agents left out.
var ACT_GROUPS=[['blocked','Waiting'],['error','Failed'],['working','Running'],['done','Finished']];
function ageText(since){var s=Math.max(0,(Date.now()-(since||Date.now()))/1000);return s<60?T('now'):s<3600?Math.floor(s/60)+'m':s<86400?Math.floor(s/3600)+'h':Math.floor(s/86400)+'d';}
function renderActivity(all,into){
  var q=ui.filter.trim().toLowerCase(),any=false;
  // In the session list's order, as Deck lists them (DeckSidebarActivity): this Mac's sessions,
  // then each host's, each session's tabs in order; not by time.
  var hostOrder=[null].concat(((P.tree()||{}).hosts||[]).map(function(h){return h.id;}));
  var at=function(x){var i=hostOrder.indexOf(x.s.host||null);return i<0?hostOrder.length:i;};
  ACT_GROUPS.forEach(function(g){
    var rows=all.filter(function(x){return !x.tab.muted&&x.p.activity===g[0]&&(!q||matches(x,q));}).sort(function(a,b){return at(a)-at(b);});
    if(!rows.length)return;any=true;
    var closed=!!ui.collapsed['act::'+g[0]],head=el('div','dw-agroup'+(closed?' closed':''));head.setAttribute('data-group',g[0]);head.appendChild(el('span',null,T(g[1])));if(g[0]==='blocked')head.appendChild(el('i'));
    var ch=el('button','gb chev');ch.type='button';ch.appendChild(sym('sessionFold'));ch.setAttribute('data-act','actfold');setTip(ch,closed?'Expand This Session':'Collapse This Session');head.appendChild(ch);into.appendChild(head);
    if(closed)return;
    rows.forEach(function(x){
      if(ui.phone){into.appendChild(phRow(x));return;}
      var p=x.p,row=el('div','dw-row dw-arow'+(p.id===cur?' sel':''));row.setAttribute('data-pane',p.id);row.setAttribute('role','button');
      var tl=agentTile(p.icon);if(p.unseen&&p.id!==cur)tl.appendChild(el('span','dw-unseen'));row.appendChild(tl);
      var cap=el('span','dw-cap');cap.appendChild(el('b',null,x.title));cap.appendChild(el('small',null,g[0]==='blocked'?T('Waiting for you to act'):x.s.name));row.appendChild(cap);
      row.appendChild(el('span','dw-age',ageText(p.since)));into.appendChild(row);
    });
  });
  if(!any){var s=P.currentSession();if(s)into.appendChild(groupHead(s,!!ui.collapsed[(s.host||'local')+'::'+s.id]));into.appendChild(el('div','dw-aempty',T(q?'No matching tabs':'No processes are reporting activity')));}
}

// ── Deck mode: a tab row dragged (DeckSidebarTabDrag, the Terminal's own drag): along its session
// the rows make room; over another session of the same host that session is outlined and a line
// marks the slot (a collapsed one opens after 0.6 s); under the host's last session the tab starts
// a new session. Esc, or a release outside the sidebar or pulled 67 px off its session, puts it
// back. The page's moveTab carries it to the server, whose events bring it to every client. ──
var dg=null,dragClickGuard=false;
function dragRows(g){return Array.prototype.slice.call(g.querySelectorAll(':scope>.dw-row[data-pane]:not(.draft)'));}
function dragSession(g){var h=g.querySelector(':scope>.dw-ghead');return h&&sessionById(h.getAttribute('data-session'));}
function dragDown(e){
  if(ui.phone||e.pointerType==='touch')return;
  if(e.button!==0||e.metaKey||e.ctrlKey||e.shiftKey||e.altKey||ui.activity||ui.filter.trim()||dg)return;
  var row=e.target.closest('.dw-row[data-pane]');
  if(!row||row.classList.contains('draft')||e.target.closest('.dw-x,.dw-rename')||row.closest('.dw-pins'))return;
  dg={pane:row.getAttribute('data-pane'),row:row,sx:e.clientX,sy:e.clientY,id:e.pointerId,on:false};
  document.addEventListener('pointermove',dragMove,true);document.addEventListener('pointerup',dragUp,true);document.addEventListener('pointercancel',dragCancel,true);
}
function dragBind(){
  // The rows (again, after the list was drawn anew): the dragged one and its session's.
  var d=dg,row=listEl.querySelector('.dw-row[data-pane="'+d.pane+'"]:not(.draft)'),g=row&&row.closest('.dw-group');
  if(!g)return false;
  d.row=row;d.group=g;d.sec=g.closest('.dw-sec');d.sibs=dragRows(g);d.from=d.sibs.indexOf(row);
  if(d.index==null)d.index=d.from;
  d.rects=d.sibs.map(function(n){return n.getBoundingClientRect();});d.rect=d.rects[d.from];
  row.classList.add('dw-lifted');
  return d.from>=0;
}
function dragBegin(){
  var d=dg,x=threadAt(d.pane);if(!x||!dragBind())return false;
  d.x=x;d.session=x.s;
  var ghost=d.row.cloneNode(true);ghost.classList.remove('sel','dw-lifted','dw-shift');ghost.removeAttribute('data-pane');ghost.classList.add('dw-ghost');
  ghost.style.width=d.rect.width+'px';ghost.style.height=d.rect.height+'px';ghost.style.left=d.rect.left+'px';ghost.style.top=d.rect.top+'px';
  root.appendChild(ghost);d.ghost=ghost;d.on=true;
  try{d.row.setPointerCapture(d.id);}catch(_e){}
  document.addEventListener('keydown',dragKey,true);
  return true;
}
function dragDamp(v){var a=Math.abs(v);return (v<0?-1:1)*Math.min(a,0.27*a+8.25);}
function dragMove(e){
  var d=dg;if(!d||e.pointerId!==d.id)return;
  var dx=e.clientX-d.sx,dy=e.clientY-d.sy;
  if(!d.on){if(Math.hypot(dx,dy)<5||!dragBegin()){if(!d.on&&Math.hypot(dx,dy)>=5)dragEnd(true);return;}}
  e.preventDefault();
  var side=sideEl.getBoundingClientRect(),list=listEl.getBoundingClientRect(),inside=e.clientX>=side.left&&e.clientX<side.right&&e.clientY>=list.top&&e.clientY<list.bottom;
  var target=inside?dragTarget(e.clientY):null;
  // Pulled off its session (the Terminal's 67 pt) with no slot there: it would go back.
  var c=d.rect.top+d.rect.height/2+dy,first=d.rects[0],last=d.rects[d.rects.length-1];
  var along=Math.max(0,(first.top+first.height/2)-c,c-(last.top+last.height/2));
  d.detached=!target&&(!inside||Math.hypot(dx,along)>66);
  var free=!!target||d.detached;
  d.ghost.style.transform='translate3d('+(free?dx:dragDamp(dx))+'px,'+dy+'px,0)';
  dragShow(target,e.clientY);
  var idx=d.from;
  if(!free){idx=0;d.rects.forEach(function(r,i){if(i!==d.from&&c>r.top+r.height/2)idx++;});}
  if(idx!==d.index||!d.shown){d.index=idx;d.shown=true;
    d.sibs.forEach(function(n,i){if(i===d.from)return;var sh=0;
      if(d.from<idx&&i>d.from&&i<=idx)sh=-d.rect.height;else if(d.from>idx&&i>=idx&&i<d.from)sh=d.rect.height;
      n.classList.add('dw-shift');n.style.transform=sh?'translateY('+sh+'px)':'';});}
}
function dragTarget(y){
  var d=dg,groups=Array.prototype.slice.call(d.sec.querySelectorAll(':scope>.dw-group'));
  for(var i=0;i<groups.length;i++){
    var r=groups[i].getBoundingClientRect();
    if(y>=r.top-3&&y<=r.bottom+3){
      if(groups[i]===d.group)return null;
      var s=dragSession(groups[i]);if(!s)return null;
      var closed=groups[i].querySelector(':scope>.dw-ghead.closed'),rows=closed?[]:dragRows(groups[i]),idx=0;
      rows.forEach(function(n){var b=n.getBoundingClientRect();if(b.top+b.height/2<y)idx++;});
      var all=dragRows(groups[i]);
      return {group:groups[i],session:s,closed:!!closed,rows:rows,index:closed?all.length:idx,
        before:!closed&&idx<rows.length?rows[idx]:null,after:(closed||idx>=rows.length)&&all.length?all[all.length-1]:null};
    }
  }
  // Under the host's last session: a new session there, while the tab leaves one behind.
  var lastG=groups[groups.length-1],next=d.sec.nextElementSibling,head=next&&next.querySelector('.dw-host');
  if(lastG&&y>lastG.getBoundingClientRect().bottom+3&&(!head||y<=head.getBoundingClientRect().bottom)&&d.session.tabs.length>1)return {newSession:true,after:lastG};
  return null;
}
function dragShow(t,y){
  var d=dg,old=d.target;d.target=t;
  if(old&&old.group&&(!t||t.group!==old.group))old.group.classList.remove('dw-drop');
  if(d.newDrop&&!(t&&t.newSession)){d.newDrop.remove();d.newDrop=null;}
  if(d.insert&&!(t&&t.group&&t.rows.length)){d.insert.remove();d.insert=null;}
  if(d.springT&&!(t&&t.group===d.springG)){clearTimeout(d.springT);d.springT=0;d.springG=null;}
  if(!t)return;
  if(t.newSession){if(!d.newDrop){d.newDrop=el('div','dw-newdrop',T('New Session'));t.after.parentNode.insertBefore(d.newDrop,t.after.nextSibling);}return;}
  t.group.classList.add('dw-drop');
  if(t.closed&&!d.springT){
    var s=t.session;d.springG=t.group;
    d.springT=setTimeout(function(){
      if(dg!==d||!d.on)return;d.springT=0;d.springG=null;
      ui.collapsed[(s.host||'local')+'::'+s.id]=false;d.render=false;lastSideKey='';d.drawing=true;renderSide();d.drawing=false;
      dragBind();dragShow(null,y);
    },600);
  }
  if(!t.rows.length)return;
  if(!d.insert){d.insert=el('div','dw-insert');root.appendChild(d.insert);}
  var gr=t.group.getBoundingClientRect(),yy=t.index<t.rows.length?t.rows[t.index].getBoundingClientRect().top-1:t.rows[t.rows.length-1].getBoundingClientRect().bottom+1;
  d.insert.style.left=(gr.left+10)+'px';d.insert.style.width=(gr.width-20)+'px';d.insert.style.top=(yy-1)+'px';
}
function dragKey(e){if(e.key==='Escape'&&dg&&dg.on){e.preventDefault();e.stopPropagation();dragEnd(true);}}
function dragCancel(e){if(dg&&e.pointerId===dg.id)dragEnd(true);}
function dragUp(e){if(dg&&e.pointerId===dg.id)dragEnd(false);}
function tabIdOf(row){var x=row&&threadAt(row.getAttribute('data-pane'));return x&&x.tab.id;}
function dragEnd(cancelled){
  var d=dg;if(!d)return;dg=null;
  document.removeEventListener('pointermove',dragMove,true);document.removeEventListener('pointerup',dragUp,true);
  document.removeEventListener('pointercancel',dragCancel,true);document.removeEventListener('keydown',dragKey,true);
  if(!d.on)return;
  dragClickGuard=true;setTimeout(function(){dragClickGuard=false;},0);
  clearTimeout(d.springT);if(d.insert)d.insert.remove();if(d.newDrop)d.newDrop.remove();
  var t=d.target;if(t&&t.group)t.group.classList.remove('dw-drop');
  var body=null,tab=d.x.tab.id;
  if(!cancelled&&!d.detached){
    if(t&&t.newSession)body={action:'moveTab',tab:tab,newSession:true};
    else if(t&&t.session){
      // Its place among all the session's tabs (the shells Deck does not list included).
      var ids=t.session.tabs.map(function(x){return x.id;}),b=tabIdOf(t.before),a=tabIdOf(t.after),at=b?ids.indexOf(b):a?ids.indexOf(a)+1:-1;
      body={action:'moveTab',tab:tab,session:t.session.id};if(at>=0)body.index=at;
    }else if(d.index!==d.from){
      var order=d.sibs.map(tabIdOf),moved=order.splice(d.from,1)[0];order.splice(d.index,0,moved);
      var without=d.session.tabs.map(function(x){return x.id;}).filter(function(id){return id!==tab;}),pos=order.indexOf(tab);
      var idx=pos+1<order.length?without.indexOf(order[pos+1]):without.indexOf(order[pos-1])+1;
      body={action:'moveTab',tab:tab,index:Math.max(0,idx)};
    }
  }
  var to=d.rect.top;if(body&&body.index!=null&&!body.session)to+=(d.index-d.from)*d.rect.height;
  var finish=function(){if(d.ghost.parentNode)d.ghost.remove();d.sibs.forEach(function(n){n.classList.remove('dw-shift');n.style.transform='';});
    d.row.classList.remove('dw-lifted');if(d.render||body){lastSideKey='';renderSide();}};
  if(body&&(body.session||body.newSession)){finish();}
  else{if(!body)d.sibs.forEach(function(n){n.style.transform='';});
    d.ghost.style.transition='transform .28s cubic-bezier(.2,.9,.3,1)';d.ghost.style.transform='translate3d(0,'+(to-d.rect.top)+'px,0)';setTimeout(finish,280);}
  if(body)P.moveTab(body);
}

// ── The sidebar's clicks and menus (DeckSidebarMenus) ──
function threadAt(pane){var all=threads(P.tree());for(var i=0;i<all.length;i++)if(all[i].p.id===pane)return all[i];return null;}
function sideClick(e){
  if(dragClickGuard)return;
  if(e.target.closest('.dw-rename'))return;
  var act=e.target.closest('[data-act]'),row=e.target.closest('.dw-row'),gh=e.target.closest('.dw-ghead'),hh=e.target.closest('.dw-host');
  var a=act&&act.getAttribute('data-act');
  if(a==='close'&&row){e.stopPropagation();closeRow(row.getAttribute('data-pane'));return;}
  if(a==='hostmenu'&&hh){var r=act.getBoundingClientRect();menu(hostMenu(hh.getAttribute('data-host')),r.left,r.bottom);return;}
  if(a==='hostnew'&&hh){var hk=hh.getAttribute('data-host');newSession(hk==='local'?null:hk);return;}
  if(a==='sessmenu'&&gh){var ms=sessionById(gh.getAttribute('data-session'));if(ms)menu(sessionMenu(ms),0,0,ms.name);return;}
  if(a==='newtab'&&gh){newDraft(gh.getAttribute('data-session'));return;}
  if(a==='actfold'){var ag=act.closest('.dw-agroup').getAttribute('data-group');ui.collapsed['act::'+ag]=!ui.collapsed['act::'+ag];lastSideKey='';renderSide();return;}
  if(row){if(ui.phone)phOpen(row.getAttribute('data-pane'));else select(row.getAttribute('data-pane'));return;}
  if(gh&&gh.getAttribute('data-session')){var s=sessionById(gh.getAttribute('data-session'));if(s){var k=(s.host||'local')+'::'+s.id;ui.collapsed[k]=!ui.collapsed[k];renderSide();}return;}
  if(hh){var sk=hh.getAttribute('data-host'),h=hostOf(sk);if(h&&h.state&&h.state!=='connected'&&h.state!=='connecting'){reconnectHost(h.id);return;}ui.collapsed['host::'+sk]=!ui.collapsed['host::'+sk];renderSide();}
}
function sideDouble(e){
  var gh=e.target.closest('.dw-ghead');
  if(gh&&gh.getAttribute('data-session')&&!e.target.closest('[data-act]')){ui.renaming={kind:'session',id:gh.getAttribute('data-session')};lastSideKey='';renderSide();}
}
function sideMenu(e){
  var row=e.target.closest('.dw-row'),gh=e.target.closest('.dw-ghead'),hh=e.target.closest('.dw-host');e.preventDefault();
  var items=null;
  if(row){var id=row.getAttribute('data-pane'),d=pendingTab(id);items=d?draftMenu(d):tabMenu(threadAt(id));}
  else if(gh&&gh.getAttribute('data-session')){var gs=sessionById(gh.getAttribute('data-session'));items=sessionMenu(gs);if(gs&&ui.phone){menu(items,0,0,gs.name);return;}}
  else if(hh)items=hostMenu(hh.getAttribute('data-host'));
  else items=backgroundMenu();
  if(items)menu(items,e.clientX,e.clientY);
}
function tabMenu(x){
  if(!x)return null;
  var s=x.s,i=s.tabs.indexOf(x.tab),filtering=!!ui.filter||ui.activity,others=((P.tree()||{}).sessions||[]).filter(function(o){return o.id!==s.id&&(o.host||null)===(s.host||null);});
  var moveTo=others.map(function(o){return {label:o.name,run:function(){P.api('POST',{action:'moveTab',tab:x.tab.id,session:o.id}).then(refreshSoon).catch(failToast);}};});
  if(moveTo.length)moveTo.push('-');
  moveTo.push({label:T('New Session'),ic:'rectangle.stack.badge.plus',run:function(){P.api('POST',{action:'moveTab',tab:x.tab.id,newSession:true}).then(refreshSoon).catch(failToast);},disabled:s.tabs.length<2});
  return [
    {label:T('Rename Tab…'),run:function(){if(ui.phone){phRename('tab',x.tab.id,x.tab.title);return;}ui.renaming={kind:'tab',id:x.tab.id};lastSideKey='';renderSide();}},
    {label:T(x.tab.muted?'Unmute Tab':'Mute Tab'),ic:x.tab.muted?'speaker.wave.2':'speaker.slash',run:function(){P.api('POST',{action:'muteTab',tab:x.tab.id,muted:!x.tab.muted}).then(refreshSoon).catch(failToast);}},
    {label:T('Copy Web Shell Link'),ic:'link',run:function(){P.copyWebShellLink(x.p.id);toast(T('Link copied'));}},
    '-',
    {label:T('Move Tab Up'),ic:'arrow.up.square',disabled:filtering||i<=0,run:function(){P.api('POST',{action:'moveTab',tab:x.tab.id,index:i-1}).then(refreshSoon).catch(failToast);}},
    {label:T('Move Tab Down'),ic:'arrow.down.square',disabled:filtering||i<0||i>=s.tabs.length-1,run:function(){P.api('POST',{action:'moveTab',tab:x.tab.id,index:i+1}).then(refreshSoon).catch(failToast);}},
    {label:T('Move Tab To'),submenu:moveTo,disabled:filtering},
    '-',
    {label:T('Focus in Terminal'),ic:'macwindow',run:function(){select(x.p.id);G._wbMode('terminal');}},
    {label:T(pinned(x)?'Unpin':'Pin Tab'),ic:pinned(x)?'pin.slash':'pin',run:function(){togglePin(x);}},
    {label:T('Copy Working Directory'),ic:'doc.on.doc',disabled:!x.p.path,run:function(){copy(x.p.path);toast(T('Working directory copied'));}},
    '-',
    {label:T('Close Pane'),ic:'xmark',hidden:x.tab.panes.length<2,run:function(){closePane(x.p.id);}},
    {label:T('Close Tab'),run:function(){closeTab(x);}}
  ];
}
function draftMenu(d){return [{label:T('Rename Tab…'),run:function(){ui.renaming={kind:'draft',id:d.id};lastSideKey='';renderSide();}},'-',{label:T('Close Tab'),run:function(){dropDraft(d.id);}}];}
function sessionMenu(s){
  if(!s)return null;var ss=((P.tree()||{}).sessions||[]),i=ss.indexOf(s);
  return [
    {label:T('New Tab in Session'),run:function(){newDraft(s.id);}},'-',
    {label:T('Rename Session…'),run:function(){if(ui.phone){phRename('session',s.id,s.name);return;}ui.renaming={kind:'session',id:s.id};lastSideKey='';renderSide();}},'-',
    {label:T('Move Session Up'),ic:'arrow.up.square',disabled:i<=0,run:function(){P.api('POST',{action:'moveSession',session:s.id,index:i-1}).then(refreshSoon).catch(failToast);}},
    {label:T('Move Session Down'),ic:'arrow.down.square',disabled:i<0||i>=ss.length-1,run:function(){P.api('POST',{action:'moveSession',session:s.id,index:i+1}).then(refreshSoon).catch(failToast);}},'-',
    {label:T('Close Session'),danger:ui.phone,run:function(){closeWith({action:'closeSession',session:s.id});}}
  ];
}
function hostMenu(sk){
  var h=hostOf(sk);
  if(!h)return [{label:fmt('New Session on {0}',T('This Mac')),ic:'rectangle.stack.badge.plus',run:function(){newSession(null);}}];
  return [
    {label:fmt('New Session on {0}',h.name||h.id),ic:'rectangle.stack.badge.plus',hidden:h.state!=='connected',run:function(){newSession(h.id);}},
    {label:T('Edit Host…'),ic:'pencil',run:function(){openPalettePage({id:'host',host:h.id});}},'-',
    {label:T('Reconnect'),ic:'arrow.clockwise',run:function(){reconnectHost(h.id);}},
    // DeckSidebarMenus: the saved host's allow_peer_control (remote_hosts.update), shared by every client.
    {label:T('Allow This Host to Control This Mac’s Terminals'),checked:!!h.allow_peer_control,run:function(){setPeerControl(h,!h.allow_peer_control);}},
    {label:T('Remove Host'),ic:'trash',run:function(){P.api('POST',{action:'removeRemoteHost',id:h.id,host:h.id}).then(refreshSoon).catch(failToast);}}
  ];
}
function setPeerControl(h,allow){
  var name=h.name||h.id;
  P.api('POST',{action:'updateRemoteHost',id:h.id,allow_peer_control:allow}).then(function(){toast(allow?fmt('{0} may now view and type into this Mac’s terminals with fugue --host mac',name):fmt('{0} can no longer control this Mac’s terminals',name));return refreshSoon();})
    .catch(function(e){toast(fmt('Change failed: {0}',G._wbWhy(e)),true);});
}
function backgroundMenu(){
  var s=P.currentSession(),name=s?(s.name.length>24?s.name.slice(0,24)+'…':s.name):'';
  var items=[{label:T('New Tab'),ic:'plus',keys:'⌘T',run:function(){newDraft();}},'-',
    {id:'renameSession',label:fmt('Rename Session “{0}”…',name),disabled:!s,run:function(){ui.renaming={kind:'session',id:s.id};lastSideKey='';renderSide();}},
    {id:'closeSession',label:fmt('Close Session “{0}”',name),disabled:!s,run:function(){closeWith({action:'closeSession',session:s.id});}},'-',
    {label:T('New Session'),ic:'rectangle.stack.badge.plus',keys:'⇧⌘N',run:function(){newSession(null);}}];
  if(((P.tree()||{}).hosts||[]).length)items.push({label:T('New Session on Host'),ic:'globe',submenu:hostChoices()});
  items.push({label:T('Add Remote Host…'),ic:'custom.globe.badge.plus',run:function(){openPalettePage({id:'addRemoteHost'});}});
  return items;
}
function hostChoices(){
  return [{label:T('This Mac'),ic:'laptopcomputer',run:function(){newSession(null);}}].concat(((P.tree()||{}).hosts||[]).map(function(h){
    return {label:(h.name||h.id)+(h.state==='connected'?'':' ('+T('Offline')+')'),ic:'globe',disabled:h.state!=='connected',run:function(){newSession(h.id);}};}));
}
function openPalettePage(page){if(G._wbPalette)G._wbPalette.openPage(page);}
function refreshSoon(){return P.refresh().then(function(){lastSideKey='';tick0();});}
// A refusal's code comes as the error itself, or as the key of one that has a message.
function refusedFor(e,code){return !!e&&(e.key===code||e.message===code);}
// `busy` where a model, an effort or a mode is typed into the terminal: the agent's own, not Fugue's.
function BUSY_AGENT(){return {busy:T('the agent is working, or its input box holds text')};}
function failToast(e){toast(T('Failed')+': '+G._wbWhy(e),true);}
function reconnectHost(id){P.api('POST',{action:'reconnectHost',host:id}).then(refreshSoon).catch(failToast);}
function togglePin(x){var k=tkey(x),i=ui.pins.indexOf(k);if(i>=0)ui.pins.splice(i,1);else ui.pins.push(k);LS.set('fugue.deck.pins',ui.pins);lastSideKey='';renderSide();}
// Inline rename (Deck's capsule field): Return commits, Esc cancels.
function renameField(value,placeholder,commit){
  var f=el('input','dw-rename');f.value=value||'';f.placeholder=T(placeholder);var done=false;
  function end(ok){if(done)return;done=true;var v=f.value.trim();ui.renaming=null;lastSideKey='';headEl._k=null;if(ok&&v!==value)commit(v);else{renderSide();renderHead();}if(ok||!ok)setTimeout(focusComposer,0);}
  f.addEventListener('keydown',function(e){e.stopPropagation();if(e.isComposing)return;if(e.key==='Enter'){e.preventDefault();end(true);}else if(e.key==='Escape'){e.preventDefault();end(false);}});
  f.addEventListener('blur',function(){end(true);});
  f.addEventListener('click',function(e){e.stopPropagation();});
  setTimeout(function(){try{f.focus();f.select();}catch(_e){P.log('deck:rename',_e);}},0);
  return f;
}
function renameTab(x,v){P.api('POST',{action:'renameTab',tab:x.tab.id,name:v}).then(function(){toast(fmt('Renamed to “{0}”',v||x.p.title));return refreshSoon();}).catch(failToast);}
function renameSession(s,v){if(!v){renderSide();return;}v=v.slice(0,128);P.api('POST',{action:'renameSession',session:s.id,name:v}).then(function(){toast(fmt('Session renamed to “{0}”',v));return refreshSoon();}).catch(failToast);}
function renameCurrent(){
  var d=pendingTab(cur),x=threadOf(cur);
  if(d)ui.renaming={kind:'draft',id:d.id,head:1};else if(x)ui.renaming={kind:'tab',id:x.tab.id,head:1};else return;
  headEl._k=null;renderHead();lastSideKey='';renderSide();
}
// Closing: Deck closes without asking; the page's server asks first for the tab the page itself
// shows (its Web Shell session ends with it), and only then does the page ask too.
function closeWith(body){
  P.api('POST',body).then(afterClose).catch(function(e){
    if(!e||e.message!=='confirm'||!e.detail)return failToast(e);
    if(e.detail.endsWebSession&&!window.confirm(T('This Web Shell was opened here: closing it ends this page’s session.')))return;
    body.confirm=true;P.api('POST',body).then(afterClose).catch(failToast);
  });
}
function afterClose(j){toast(T('Thread closed'));if(j&&j.pane&&j.ticket&&P.go){P.go(j.pane,j.ticket);return;}refreshSoon();}
function closeTab(x){closeWith({action:'closeTab',tab:x.tab.id});}
function closePane(pane){closeWith({action:'closePane',pane:pane});}
function closeRow(id){var d=pendingTab(id);if(d){dropDraft(id);return;}var x=threadAt(id);if(!x)return;
  // A split tab closes its pane, a tab of one pane the tab (DeckStore.closeWindow).
  if(x.tab.panes.length>1)closePane(x.p.id);else closeTab(x);}
function selectAfterClose(){var first=threads(P.tree())[0];cur=null;if(first)select(first.p.id);else{renderSide();renderHead();renderBody(true);}}

// ── New tabs and sessions (DeckStore.createNewTab / createNewSession): a draft until its first
// message starts the agent chosen in the composer (agent.launch through nav deckLaunch) ──
var ADJ=['amber','brisk','calm','clever','crisp','eager','gentle','golden','lucid','mellow','nimble','quiet','rapid','silver','steady','swift','vivid','witty'];
var NOUN=['harbor','meadow','river','summit','canyon','forest','lagoon','orbit','prairie','reef','ridge','spruce','tundra','valley','willow','comet','delta','glacier'];
function randomName(){return ADJ[Math.floor(Math.random()*ADJ.length)]+'-'+NOUN[Math.floor(Math.random()*NOUN.length)];}
function agentsFor(host){var h=host&&hostOf(host),list=(h&&h.launch)||(P.tree()||{}).launch||[];return list.filter(function(o){return o.id!=='shell';});}
function lastAgent(){return LS.get('fugue.deck.agent','claude');}
function cwdFor(sid){
  var x=threadOf(cur);if(x&&(!sid||x.s.id===sid))return x.p.path;
  var s=sid?sessionById(sid):P.currentSession();if(!s)return '';
  var tab=s.tabs.filter(function(t){return t.id===s.active;})[0]||s.tabs[0],p=tab&&(tab.panes.filter(function(q){return q.id===tab.focused;})[0]||tab.panes[0]);
  return p?p.path:'';
}
function newDraft(sid){
  if(!sid){var x=threadOf(cur),d0=pendingTab(cur);sid=x?x.s.id:d0?d0.session:(P.currentSession()||{}).id;}
  var s=sid&&sessionById(sid);
  if(!s){newSession(null);return;}
  var d={id:'deck-new-'+(++ui.pendSeq),session:s.id,host:s.host||null,cwd:cwdFor(s.id),agent:lastAgent(),title:T('New Agent')};
  ui.pending.push(d);select(d.id);if(ui.phone)phShow('thread');
}
function newSession(host){
  var d={id:'deck-new-'+(++ui.pendSeq),session:null,host:host||null,cwd:host?'~':cwdFor(null),agent:lastAgent(),title:T('New Agent'),sessionName:randomName()};
  ui.pending.push(d);select(d.id);if(ui.phone)phShow('thread');
}
function dropDraft(id){
  ui.pending=ui.pending.filter(function(d){return d.id!==id;});delete drafts[id];delete pend[id];
  if(cur===id){cur=null;if(ui.phone)phShow('list');var first=threads(P.tree())[0];if(first)select(first.p.id);else{lastSideKey='';renderSide();renderHead();renderBody(true);}}
  else{lastSideKey='';renderSide();}
}
// The first message: the agent starts in the draft's folder with it as its prompt.
function launchDraft(d,text){
  if(d.launching)return;
  if(cur===d.id&&ta.value===text){ta.value='';drafts[d.id]='';autosize();}
  // Shown as sent at once; the text is back in the composer if it is not.
  d.launching=true;pend[d.id]=[{text:text,launch:true,sent:true,at:Date.now(),from:null,before:0}];lastSideKey='';renderSide();renderBody(true);
  function back(){
    d.launching=false;delete pend[d.id];lastSideKey='';lastConvKey='';renderSide();renderBody();
    if(cur!==d.id){if(!drafts[d.id])drafts[d.id]=text;}
    else if(!ta.value){ta.value=text;drafts[d.id]=text;autosize();syncSend();}
  }
  // The folder first (DeckStore.passFolderGate): a missing one can be created.
  if(d.folderOK)startDraft(d,text,back);
  else folderGate(d,function(){d.folderOK=true;if(d.launching)startDraft(d,text,back);else launchDraft(d,text);},back);
}
function startDraft(d,text,back){
  var body={action:'deckLaunch',agent:d.agent,cwd:d.cwd||undefined,prompt:text,model:d.model||undefined,effort:d.effort||undefined,speed:launchSpeed(d.id,'draft',d.host,d.agent,d.model),label:d.named?d.title:undefined};
  if(d.session)body.session=d.session;else{body.host=d.host||undefined;body.sessionLabel=d.sessionName;}
  LS.set('fugue.deck.agent',d.agent);
  P.api('POST',body).then(function(j){
    var pane=j&&j.pane;
    return P.refresh().then(function(){
      ui.pending=ui.pending.filter(function(x){return x!==d;});
      if(pane&&threadOf(pane))landDraft(d,pane);
      else if(pane){d.waitFor=pane;ui.pending.push(d);}
      lastSideKey='';renderSide();
    });
  }).catch(function(e){
    back();
    toast(e&&e.message==='cwd'?fmt('The folder does not exist on {0}',d.host?(hostOf(d.host)||{}).name||d.host:T('This Mac')):T('Could not start the agent')+': '+G._wbWhy(e),true);
  });
}
// The draft's tab is there: its prompt, and what was typed since, go on in it.
function landDraft(d,pane){
  if(pend[d.id]){pend[pane]=pend[d.id].concat(pend[pane]||[]);delete pend[d.id];settlePending(pane);}
  if(cur===d.id){if(ta.value)drafts[pane]=ta.value;cur=null;select(pane);}
}
// A launched draft waits for its tab to show in the tree, then becomes it.
function settleDrafts(){
  ui.pending.slice().forEach(function(d){if(d.waitFor&&threadOf(d.waitFor)){ui.pending.splice(ui.pending.indexOf(d),1);landDraft(d,d.waitFor);lastSideKey='';}});
}

// ── The header (DeckThreadHeaderView): tile, title, path; at the right the draft's close and the
// side panel's toggle ──
function renderHead(){
  if(!headEl)return;
  var th=threadOf(cur),d=pendingTab(cur),s=cur&&S(cur);
  if(ui.phone)return phoneHead(th,d,s);
  var k=JSON.stringify([cur,ui.side,ui.renaming,inspOpen(),th&&[th.title,th.p.icon,th.p.path,th.s.name],d&&[d.title,d.named,d.cwd,d.agent,d.launching],s&&s.t&&s.t.agent_name,dark()]);
  if(headEl._k===k)return;headEl._k=k;headEl.textContent='';
  var title,path,help,icon=null;
  if(th){title=th.title;path=headPath(th.p.path,title,th.s.host);icon=th.p.icon;
    help=[title,[agentName(s&&s.t,th),th.s.name,th.s.host&&(hostOf(th.s.host)||{}).name].filter(Boolean).join(' · '),th.p.path,T('Double-click to rename this conversation')].join('\n');}
  else if(d){title=d.named?d.title:T('New Agent');path=headPath(d.cwd,'',d.host);help=[title,d.cwd,T('Double-click to name the new tab')].join('\n');}
  else if(cur&&P.locateId(cur)){var at=P.locateId(cur),pn=at.pane||{};title=(at.tab&&at.tab.title)||pn.title||'';icon=pn.icon||'terminal';path=headPath(pn.path,title,at.session&&at.session.host);help=[title,pn.path].join('\n');}
  else{title=T('New Conversation');path='';}
  if(icon){var img=document.createElement('img');img.className='dw-hicon';img.alt='';img.src=tileURL(icon);headEl.appendChild(img);}
  else{var pi=el('span','dw-hicon pend');pi.appendChild(svg('sparkles',9));headEl.appendChild(pi);}
  var renaming=ui.renaming&&ui.renaming.head&&((th&&ui.renaming.kind==='tab'&&ui.renaming.id===th.tab.id)||(d&&ui.renaming.kind==='draft'&&ui.renaming.id===d.id));
  if(renaming)headEl.appendChild(renameField(th?th.tab.title:d.title,th?'Conversation title':'Tab title',function(v){if(th)renameTab(th,v);else{d.title=v||d.title;d.named=!!v;lastSideKey='';renderSide();renderHead();}}));
  else headEl.appendChild(el('span','t',title));
  if(path)headEl.appendChild(el('span','p',path));
  headEl.title=help||'';
  var acts=el('div','dw-hact');
  if(d){var xb=el('button');xb.type='button';xb.appendChild(svg('xmark',11));setTip(xb,'Close This Tab','⌘W');xb.addEventListener('click',function(){dropDraft(d.id);});acts.appendChild(xb);}
  if(th){var ib=el('button',inspOpen()?'on':'');ib.type='button';ib.appendChild(svg('sideright',11));setTip(ib,'Toggle the Changes and Files Panel','⌘D');ib.addEventListener('click',toggleInspector);acts.appendChild(ib);}
  headEl.appendChild(acts);
}
// DeckThreadHeaderContent.displayPath: `~` for home, nothing when the title says it, `host:path` remote.
function headPath(cwd,title,host){
  var h=host&&(hostOf(host)||{}).name,c=String(cwd||'').trim();if(!c)return h||'';
  var p=host?remoteHome(c):shortPath(c),t=String(title||'').trim();
  if(t&&(t===p||t===c||(p.length>1&&t.slice(-p.length)===p)))return h||'';
  return h?h+':'+p:p;
}

// ── The body: the conversation, or the draft hero (DeckDraftHeroView) over the centred composer ──
function renderBody(toEnd){
  if(!mainEl)return;
  var d=pendingTab(cur),hero=!!d&&!d.launching||!d&&(!threadOf(cur)&&!(cur&&P.locateId(cur)));
  mainEl.classList.toggle('draft',hero);
  if(hero){
    var fh=ui.phone?mainEl:heroEl;
    if(footEl.parentNode!==fh){var had=document.activeElement===ta;fh.appendChild(footEl);if(had)focusComposer(true);}
    renderHero(d);renderFoot(null,'idle',d?agentTitle(d.agent,d.host):'',null);return;
  }
  if(footEl.parentNode!==mainEl){var had2=document.activeElement===ta;mainEl.appendChild(footEl);if(had2)focusComposer(true);}
  renderConv(toEnd);
}
function renderHero(d){
  if(ui.phone)return phoneHero(d);
  var k=JSON.stringify([d&&[d.id,d.cwd,d.host,d.agent]]);if(heroHead._k===k)return;heroHead._k=k;heroHead.textContent='';
  var cwd=d?d.cwd:cwdFor(null),h=el('h1'),name=dirName(cwd)||cwd||'~';
  h.appendChild(el('span',null,T('What should we do in')));
  var fb=el('button');fb.type='button';fb.appendChild(el('span',null,name));fb.appendChild(svg('chevdown',11));fb.setAttribute('aria-label',T('Working folder')+': '+name);
  fb.addEventListener('click',function(e){folderMenu(d,e.currentTarget.getBoundingClientRect());});
  h.appendChild(fb);h.appendChild(el('span',null,T('?')));heroHead.appendChild(h);
  if(d&&d.host){var hh=el('div','hh');hh.appendChild(svg('globe',11));hh.appendChild(el('span',null,(hostOf(d.host)||{}).name||d.host));heroHead.appendChild(hh);}
}
// The folder menu: this host's recent folders (the tree's panes), then a path typed in.
function folderMenu(d,r){
  if(!d){newDraft();d=pendingTab(cur);if(!d)return;}
  var seen={},items=[];
  threads(P.tree()).concat([]).forEach(function(x){if((x.s.host||null)===(d.host||null)&&x.p.path&&x.p.path!==d.cwd&&!seen[x.p.path]){seen[x.p.path]=1;items.push({label:shortPath(x.p.path),run:function(){setDraftCwd(d,x.p.path);}});}});
  if(items.length){items.unshift({label:T('Recent Folders'),disabled:true});items.push('-');}
  items.push({label:T('Enter a Path…'),run:function(){pathSheet(d);}});
  menu(items,r.left,r.bottom+4);
}
function setDraftCwd(d,path){d.cwd=path;d.folderOK=false;heroHead._k=null;renderHero(d);headEl._k=null;renderHead();renderFoot(null,'idle',agentTitle(d.agent,d.host),null);}
function agentTitle(id,host){var a=agentsFor(host).filter(function(o){return o.id===id;})[0];return a?a.title:(AGENT_NAMES[id]||id||'');}
// The conversation's own states (DeckConversationView): reading, and a conversation with no turns.
function stateNode(kind,th,t){
  if(kind==='loading'){var l=el('div','dw-state0');l.appendChild(el('span','dw-spin'));l.appendChild(el('span',null,T('Syncing the thread’s context…')));return l;}
  var f=el('div','dw-fresh'),img=document.createElement('img');img.alt='';img.src=tileURL(th&&th.p.icon||'terminal');f.appendChild(img);
  f.appendChild(el('b',null,fmt('New {0} conversation',agentName(t,th))));if(th&&th.p.path)f.appendChild(el('code',null,shortPath(th.p.path)));
  f.appendChild(el('span',null,T('Type a task below; @ references files, / runs commands.')));return f;
}

// ── Selecting a thread ──
function select(pane){
  if(!pane||pane===cur)return;
  if(comp.picker)closePicker();
  if(cur)drafts[cur]=ta.value;
  cur=pane;lastConvKey='';ta.value=drafts[cur]||'';autosize();ui.renaming=null;
  lastSideKey='';renderSide();renderHead();renderBody(true);renderInspector();if(!pendingTab(pane)){fetchNow();markSeen(pane);}
  syncSend();focusComposer();
}
function stepThread(d){var all=orderedThreads();if(!all.length)return;var i=all.indexOf(cur);select(all[((i<0?0:i+d)+all.length)%all.length]);}
// Deck's order for ⌘[ ⌘] and ⌘1–9: the sidebar's, drafts after their session's tabs.
function orderedThreads(){var out=[];threads(P.tree()).forEach(function(x){out.push(x.p.id);});ui.pending.forEach(function(d){out.push(d.id);});return out;}

// ── The command palette (DeckCommandPaletteView, ⌘K): every thread, then Deck's actions ──
var pal=null;
function togglePalette(){if(pal)closePalette();else openPalette();}
function closePalette(){if(!pal)return;pal.scrim.remove();pal=null;focusComposer();}
function openPalette(){
  var scrim=el('div','dw-pscrim'),box=el('div','dw-pal'),head=el('div','ph'),input=el('input'),list=el('div','pl'),foot=el('div','pf');
  head.appendChild(svg('search',13));input.placeholder=T('Search conversations, projects or run a command…');head.appendChild(input);head.appendChild(el('span','dw-kc','esc'));
  box.appendChild(head);box.appendChild(list);box.appendChild(foot);scrim.appendChild(box);root.appendChild(scrim);
  pal={scrim:scrim,sel:0,rows:[]};
  scrim.addEventListener('mousedown',function(e){if(e.target===scrim)closePalette();});
  function entries(){
    var rows=threads(P.tree()).map(function(x){return {icon:x.p.icon,title:x.title,sub:[x.s.name,shortPath(x.p.path)].filter(Boolean).join(' · '),cur:x.p.id===cur,run:function(){select(x.p.id);}};});
    var dark=document.documentElement.getAttribute('data-appearance')==='dark';
    return rows.concat([
      {glyph:'plus',title:T('New Tab (Choose an Agent)'),sub:T('Opens a tab in this session and picks a coding agent'),keys:'⌘T',run:function(){newDraft();}},
      {glyph:'stackplus',title:T('Create a New Session'),sub:T('Creates a new session and opens its first agent tab'),keys:'⇧⌘N',run:function(){newSession(null);}},
      {glyph:'squarepen',title:T('New Agent Conversation'),sub:T('Starts a new agent tab quickly'),keys:'⌘N',run:function(){newDraft();}},
      {glyph:'network',title:T('Connect to a Remote Fugue Server'),sub:T('Adds a remote host over HTTP / WebSocket or a relay link'),keys:'⌘⇧K',run:function(){openPalettePage({id:'addRemoteHost'});}},
      {glyph:'sideright',title:T('Show/Hide the Diff and Files Panel'),sub:T('Git changes and the workspace’s files'),keys:'⌘D',run:toggleInspector},
      {glyph:'sideleft',title:T('Show/Hide the Sidebar'),sub:T('Focus on one conversation'),keys:'⌘B',run:toggleSidebar},
      {glyph:dark?'sun':'moon',title:T(dark?'Switch to Light Appearance':'Switch to Dark Appearance'),sub:T('Window chrome, code highlighting and diff colours follow'),keys:'⌘⇧T',run:toggleAppearance}
    ]);
  }
  function draw(){
    var q=input.value.trim().toLowerCase().split(/\s+/).filter(Boolean);
    pal.rows=entries().filter(function(r){var hay=(r.title+' '+(r.sub||'')+' '+(r.keys||'')).toLowerCase();return q.every(function(w){return hay.indexOf(w)>=0;});});
    pal.sel=Math.min(pal.sel,Math.max(0,pal.rows.length-1));list.textContent='';
    if(!pal.rows.length)list.appendChild(el('div','pe',T('No matching conversations or commands')));
    pal.rows.forEach(function(r,i){
      var row=el('div','dw-prow'+(i===pal.sel?' sel':'')),ic=el('span','pi');
      if(r.icon){var im=document.createElement('img');im.alt='';im.src=tileURL(r.icon);ic.appendChild(im);}else ic.appendChild(svg(r.glyph,13));row.appendChild(ic);
      var tt=el('span','pt');tt.appendChild(el('b',null,r.title));if(r.sub)tt.appendChild(el('small',null,r.sub));row.appendChild(tt);
      if(r.cur)row.appendChild(el('span','cur',T('Current')));if(r.keys)row.appendChild(el('span','dw-kc',r.keys));
      row.addEventListener('mousemove',function(){if(pal.sel!==i){pal.sel=i;draw();}});
      row.addEventListener('click',function(){closePalette();r.run();});
      list.appendChild(row);
    });
    foot.textContent=fmt('↑↓ choose · ↵ run · {0} items',pal.rows.length);
    var s=list.children[pal.sel];if(s&&s.scrollIntoView)s.scrollIntoView({block:'nearest'});
  }
  input.addEventListener('input',function(){pal.sel=0;draw();});
  input.addEventListener('keydown',function(e){
    e.stopPropagation();if(e.isComposing)return;
    if(e.key==='Escape'){e.preventDefault();closePalette();}
    else if(e.key==='ArrowDown'||e.key==='ArrowUp'){e.preventDefault();var n=pal.rows.length;if(n){pal.sel=(pal.sel+(e.key==='ArrowDown'?1:-1)+n)%n;draw();}}
    else if(e.key==='Enter'){e.preventDefault();var r=pal.rows[pal.sel];if(r){closePalette();r.run();}}
    else if((e.metaKey||e.ctrlKey)&&(e.key==='k'||e.key==='K')){e.preventDefault();closePalette();}
  });
  draw();setTimeout(function(){input.focus();},0);
}
function toggleAppearance(){var dark=document.documentElement.getAttribute('data-appearance')==='dark';PR.set({colorScheme:dark?'light':'dark'});}

// ── Deck's keys (FugueDeckApp's commands) while Deck mode shows; the browser keeps ⌘T, ⌘N, ⌘W
// and ⌘1–9 unless the page is in full screen with the keyboard locked (Chromium) ──
function deckKey(e){
  if(!on||!P.isDesktopDocked())return false;
  if(document.querySelector('#pal-scrim.show,#set-sheet.show,.mk-menu'))return false;
  var m=(e.metaKey||e.ctrlKey)&&!(e.metaKey&&e.ctrlKey),c=e.code||'',k=e.key,s=e.shiftKey,a=e.altKey;
  // The model picker open: Esc closes it, ⌘1–⌘9 (Ctrl on other systems) pick its rows.
  if(comp.picker&&!ui.phone){
    if(k==='Escape'&&!m&&!s&&!a){e.preventDefault();e.stopPropagation();closePicker();return true;}
    if(m&&!s&&!a&&/^(Digit|Numpad)[1-9]$/.test(c)&&(IS_MAC?e.metaKey:e.ctrlKey)){e.preventDefault();e.stopPropagation();pickNth(+c.slice(-1));return true;}
  }
  if(!m)return false;
  var run=null;
  if(!s&&!a&&c==='KeyK')run=togglePalette;
  else if(s&&!a&&c==='KeyK')run=function(){openPalettePage({id:'addRemoteHost'});};
  else if(!s&&!a&&(c==='KeyT'||c==='KeyN'))run=function(){newDraft();};
  else if(s&&!a&&c==='KeyN')run=function(){newSession(null);};
  else if(!s&&!a&&c==='KeyW')run=function(){if(pendingTab(cur))dropDraft(cur);else{var x=threadOf(cur);if(x)closeRow(x.p.id);}};
  else if(!s&&!a&&c==='KeyB')run=toggleSidebar;
  else if(!s&&!a&&(k==='.'||c==='Period'))run=toggleActivity;
  else if(!s&&!a&&c==='KeyD'||!s&&a&&c==='KeyI')run=toggleInspector;
  else if(s&&!a&&c==='KeyT')run=toggleAppearance;
  else if(s&&!a&&c==='KeyM')run=function(){openPicker();};
  else if(!s&&!a&&(c==='BracketLeft'||c==='BracketRight'))run=function(){stepThread(c==='BracketLeft'?-1:1);};
  else if(!s&&!a&&/^(Digit|Numpad)[1-9]$/.test(c))run=function(){var all=orderedThreads(),n=+c.slice(-1);if(all[n-1])select(all[n-1]);};
  if(!run)return false;
  e.preventDefault();e.stopPropagation();run();return true;
}

// ── Links (DeckLinkClick): a click opens the side panel's Preview, ⌘-click a new browser tab; a
// right-click opens the link's menu (DeckLinkMenu), in place of the browser's own ──
function linkAt(e){var a=e.target.closest&&e.target.closest('a[href],a[data-deck-path]');return a&&colEl.contains(a)?a:null;}
function linkClick(e){
  var a=linkAt(e);if(!a)return;
  var path=a.getAttribute('data-deck-path');
  // A file path in the conversation: the side panel's Preview, as Deck's openPathInPreview (the
  // server reads only inside the thread's folder; a path elsewhere is copied).
  if(path!=null){e.preventDefault();e.stopPropagation();openPath(path);return;}
  var href=a.getAttribute('data-deck-link')||a.getAttribute('href');if(!/^https?:/i.test(href))return;
  e.preventDefault();e.stopPropagation();
  // A phone cannot reach the machine's own pages: they open in the viewer, on the preview origin.
  if(ui.phone&&pvOrigin({url:href}))return openPreview(href);
  if(e.metaKey||e.ctrlKey||ui.phone)openOut({url:href});else openPreview(href);
}
function linkMenu(e){
  if(ui.phone)return;
  var a=linkAt(e);if(!a)return;
  var path=a.getAttribute('data-deck-path'),href=a.getAttribute('data-deck-link')||a.getAttribute('href'),items;
  function it(icon,label,run){return {icon:svg(icon,13),label:T(label),run:run};}
  if(path!=null)items=[it('sideright','Open in Side Panel',function(){openPath(path);}),it('copy','Copy path',function(){copy(path);toast(T('Path copied'));})];
  else if(/^https?:/i.test(href))items=[it('sideright','Open in Side Panel',function(){openPreview(href);}),it('safari','Open in Browser',function(){openOut({url:href});}),
    it('copy','Copy Link',function(){copy(href);toast(T('Link copied'));})];
  else return;
  e.preventDefault();e.stopPropagation();menu(items,e.clientX,e.clientY);
}
function openPath(path){
  var th=threadOf(cur),cwd=String(th&&th.p.path||'').replace(/\/+$/,''),p=String(path).replace(/^file:\/\//,'').replace(/(#L?\d+.*|:\d+(:\d+)?)$/,'');
  if(p.indexOf('~/')===0){var h=(P.tree()||{}).home;if(h)p=h+p.slice(1);}
  if(cwd&&p.indexOf(cwd+'/')===0)p=p.slice(cwd.length+1);
  // A path out of the thread's folder is read where it is (absolute, `~/…`); on a remote host's
  // thread only the folder's files are (the server reads this computer's).
  if(cwd&&p[0]!=='/'&&p[0]!=='~'&&/(^|\/)\.\.(\/|$)/.test(p))p=cwd+'/'+p;
  if(!p||(th&&th.s.host&&(p[0]==='/'||p[0]==='~'||/(^|\/)\.\.(\/|$)/.test(p)))){copy(path);toast(T('Path copied'));return;}
  openInsp();insp.preview={file:p};insp.tab='preview';renderInspector(true);headEl._k=null;renderHead();
}

// ── The preview origin (web_terminal_preview.rs): pages on the loopback or the local network of the
// thread's machine (index.html's viaServer) and the files a browser renders itself (HTML with its
// folder, PDF, SVG, video, audio; this computer's only) are shown from a second port of the server,
// never from this page's origin: the server answers deckPreview with a URL carrying a single-use
// ticket. ──
var PV_FILE=/\.(html?|xhtml|pdf|svg|mp4|m4v|webm|mov|ogv|mp3|wav|m4a|aac|ogg|oga|opus|flac)$/i;
// What deckPreview is asked for this preview, or null when it is not one for the preview origin.
function pvOrigin(pv){
  if(pv.url)return !pv.direct&&P.viaServer(pv.url)?{url:pv.url}:null;
  var th=threadOf(cur);if(th&&th.s.host)return null;
  return pv.file&&PV_FILE.test(pv.file)?{file:pv.file}:null;
}
function pvAsk(what){return P.api('POST',Object.assign({action:'deckPreview',pane:cur},what));}
function pvError(e){
  var k=e&&e.message;
  if(k==='relay')return T('This relay has no preview port, so pages and files on the computer running Fugue cannot be shown here.');
  if(k==='unavailable')return T('Previews are unavailable: this server has no preview port.');
  return T('Could not open the preview')+': '+G._wbWhy(e);
}
// Open in Browser: the address itself where it works from here, else the preview origin's (a
// fresh ticket; the tab is opened at once, before the answer, so no popup blocker stops it).
function openOut(pv){
  if(pv.url)return P.openWeb(pv.url,cur,function(e){toast(pvError(e));});
  var what=pvOrigin(pv);if(!what)return;
  var w=window.open('','_blank');if(w)w.opener=null;
  pvAsk(what).then(function(j){if(w)w.location.href=j.url;}).catch(function(e){if(w)w.close();toast(pvError(e));});
}

// ── The composer (DeckComposerView): the cards that ask, the card with its field, chips, quotes and
// footer (+, context meter, model, permissions, send), the folder under it ──
var UI_CSS2=[
'.dw-foot{padding:0 20px 10px}',
'.dw-comp{position:relative;border-radius:16px}html[data-appearance="dark"] .dw-comp{box-shadow:none}',
'.dw-comp textarea{min-height:64px;max-height:218px;padding:12px 14px 4px;font:13.5px/21px var(--d-font);caret-color:var(--d-accent)}',
'.dw-comp.chips textarea{padding-top:2px}',
'.dw-bar{height:auto;gap:8px;padding:0 8px 8px}',
'.dw-ctl{display:inline-flex;align-items:center;gap:6px;height:28px;padding:0 8px;border:0;border-radius:8px;background:none;color:var(--d-fg2);font:500 12.5px/1 var(--d-font);white-space:nowrap}',
'.dw-ctl:hover{background:var(--d-hover)}.dw-ctl.on{background:var(--d-sel)}.dw-ctl:disabled{opacity:.55}',
'.dw-ctl.plus{width:28px;padding:0;justify-content:center;color:var(--d-fg2)}',
'.dw-ctl img{width:15px;height:15px}.dw-ctl .mt{max-width:184px;overflow:hidden;text-overflow:ellipsis;color:var(--d-fg);font-weight:600}.dw-ctl .ef{font:400 11.5px/1 var(--d-font);color:var(--d-fg2)}',
'.dw-ctl .pd{width:5px;height:5px;border-radius:50%;background:var(--d-accent)}.dw-ctl.handoff{background:var(--d-accent-soft);box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--d-accent) 45%,transparent)}',
'.dw-ctx{display:inline-flex;align-items:center;gap:5px;height:28px;color:var(--d-fg2);font:500 11px/1 var(--d-font);font-variant-numeric:tabular-nums}',
'.dw-ctx svg circle{fill:none;stroke-width:2}.dw-ctx .tr{stroke:var(--d-border2)}.dw-ctx .fg{stroke:var(--d-accent)}.dw-ctx.hot .fg{stroke:var(--d-amber)}',
'.dw-perm.bypass{color:var(--d-amber)}.dw-perm.unknown{color:var(--d-fg3)}.dw-aicon{display:inline-block;flex:0 0 auto}',
'.dw-send{width:32px;height:32px;margin-left:0}.dw-send svg{width:13.5px;height:13.5px}.dw-send svg *{stroke-width:1.6}',
'.dw-send:disabled{opacity:1;background:rgba(var(--d-fg-rgb),.12);color:var(--d-fg3)}',
// Stop (DeckComposerView's): the red at 90 %, a 9 pt white square with 2 pt corners in the middle (the
// glyph drawn at 12 px).
'.dw-send.stop{background:color-mix(in srgb,var(--d-red) 90%,transparent);color:#fff}.dw-send.stop svg{width:12px;height:12px}',
'.dw-send.handoff{background:var(--d-accent);color:#fff}',
'.dw-under{min-height:0}.dw-strip{gap:12px;padding:0 7px;font:11px/1.3 var(--d-mono)}.dw-strip .cwd{cursor:default}.dw-strip .cwd:hover{color:var(--d-fg2)}',
'.dw-strip .br{display:inline-flex;align-items:center;gap:4px}.dw-strip .ad{color:var(--d-green)}.dw-strip .de{color:var(--d-red)}',
'.dw-strip .hs.fold{gap:5px;color:var(--d-fg);font:12.5px/1.2 var(--d-font)}.dw-strip .hs{display:inline-flex;align-items:center;gap:4px;padding:2px 4px;border:0;border-radius:5px;background:none;color:var(--d-fg3);font:11px/1 var(--d-font)}.dw-strip .hs:hover{background:var(--d-hover);color:var(--d-fg2)}',
// Chips (DeckAttachmentChips) and quotes (DeckSentQuoteCard).
'.dw-chips{display:flex;gap:6px;overflow-x:auto;padding:10px 14px 4px;scrollbar-width:none}.dw-chips:empty{display:none}',
'.dw-chip{position:relative;flex:0 0 auto;display:inline-flex;align-items:center;gap:5px;max-width:220px;height:24px;padding:0 8px;border-radius:12px;background:var(--d-pill);color:var(--d-fg);font:500 11px/1 var(--d-font)}',
'.dw-chip svg{color:var(--d-accent)}.dw-chip span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dw-chip.ref span{font-family:var(--d-mono)}',
'.dw-chip.img{height:56px;padding:0;border-radius:8px;background:var(--d-code);overflow:visible}.dw-chip.img img{height:56px;max-width:112px;min-width:42px;border-radius:8px;object-fit:cover}',
'.dw-chip .rm{position:absolute;right:-5px;top:-5px;display:none;width:16px;height:16px;padding:0;border:0;border-radius:50%;background:rgba(0,0,0,.62);color:#fff;align-items:center;justify-content:center}.dw-chip:hover .rm{display:inline-flex}',
'.dw-chip:not(.img) .rm{position:static;display:inline-flex;width:14px;height:14px;background:none;color:var(--d-fg3)}',
'.dw-quotes{display:flex;flex-direction:column;gap:6px;padding:10px 14px 0}.dw-quotes:empty{display:none}',
'.dw-quote{position:relative;display:flex;gap:8px;padding:6px 8px 6px 12px;border:1px solid var(--d-border);border-radius:8px;background:var(--d-pill)}',
'.dw-quote::before{content:"";position:absolute;left:4px;top:6px;bottom:6px;width:2.5px;border-radius:1.25px;background:color-mix(in srgb,var(--d-accent) 70%,transparent)}',
'.dw-quote .qb{flex:1;min-width:0}.dw-quote .qh{font:600 10.5px/1.3 var(--d-font);color:var(--d-fg3)}.dw-quote .qt{font-size:11.5px;line-height:1.4;color:var(--d-fg2);display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden;white-space:pre-wrap}',
'.dw-quote button{width:16px;height:16px;padding:0;border:0;background:none;color:var(--d-fg3)}',
// The @ and / list (DeckComposerView's popover): 8 above the card.
'.dw-pop{position:absolute;left:0;right:0;bottom:calc(100% + 8px);z-index:6;max-height:252px;overflow-y:auto;padding:6px;border-radius:11px;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 4px 14px rgba(0,0,0,.14)}',
'.dw-prow2{display:flex;align-items:center;gap:8px;height:30px;padding:0 8px;border-radius:7px;color:var(--d-fg);font-size:12px;white-space:nowrap}.dw-prow2.sel{background:var(--d-sel)}',
'.dw-prow2 svg{color:var(--d-fg3)}.dw-prow2 .nm{font:12px var(--d-mono)}.dw-prow2 .tr{font:600 12px var(--d-mono)}.dw-prow2 .hn{font:11px var(--d-mono);color:var(--d-fg3)}',
'.dw-prow2 .ds{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;color:var(--d-fg3);font-size:11.5px}.dw-prow2 .dr{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;direction:rtl;text-align:left;color:var(--d-fg3);font-size:11px}',
'.dw-prow2 .src{padding:1px 6px;border-radius:6px;background:var(--d-pill);color:var(--d-fg3);font-size:10px}.dw-prow2 .chg{color:var(--d-amber);font-size:10.5px}.dw-prow2 .kc{margin-left:auto}',
// The handoff divider (DeckComposerView: 上下文交接).
'.dw-handoff{display:flex;align-items:center;gap:8px;color:var(--d-fg3);font-size:11.5px}.dw-handoff::before,.dw-handoff::after{content:"";flex:1;height:1px;background:var(--d-border)}',
'.dw-handoff .cap{display:inline-flex;align-items:center;gap:6px;padding:4px 10px;border:1px solid var(--d-border);border-radius:14px;background:var(--d-card);color:var(--d-fg2)}.dw-handoff img{width:14px;height:14px}',
'.dw-handoff label{display:inline-flex;align-items:center;gap:4px}.dw-handoff button{padding:0;border:0;background:none;color:var(--d-fg3)}',
// The gate cards: a question, an approval (DeckClaudeQuestionCard, the approval banner).
'.dw-gate{position:relative;padding:12px 14px 12px 18px;border-radius:12px;background:var(--d-raised);border:1px solid var(--d-border2);box-shadow:0 2px 10px rgba(0,0,0,.06)}',
'html[data-appearance="dark"] .dw-gate{box-shadow:0 2px 10px rgba(0,0,0,.3)}',
'.dw-gate::before{content:"";position:absolute;left:8px;top:10px;bottom:10px;width:3px;border-radius:1.5px;background:var(--d-accent)}',
'.dw-gate.amber{border-color:color-mix(in srgb,var(--d-amber) 45%,transparent)}.dw-gate.amber::before{background:var(--d-amber)}',
'.dw-gate .gh{display:flex;align-items:center;gap:6px;color:var(--d-fg3);font:500 11px/1.3 var(--d-font)}.dw-gate .gh svg{color:var(--d-accent)}',
'.dw-gate.amber .gh{color:var(--d-amber);font-weight:600;font-size:11.5px}.dw-gate.amber .gh svg{color:var(--d-amber)}',
'.dw-gate .gm{margin-top:8px;font:500 12.8px/1.45 var(--d-font);white-space:pre-wrap;color:var(--d-fg)}',
'.dw-gate .gq{max-height:440px;overflow-y:auto;display:flex;flex-direction:column;gap:14px;margin-top:10px}',
'.dw-gate .qhd{display:inline-block;margin-bottom:6px;padding:2px 7px;border-radius:8px;background:var(--d-accent-soft);color:var(--d-accent);font:600 10.5px/1.3 var(--d-font)}',
'.dw-gate .qq{font:600 12.8px/1.4 var(--d-font);color:var(--d-fg)}.dw-gate .qm{margin-left:6px;font:400 10.5px var(--d-font);color:var(--d-fg3)}',
'.dw-gate .qo{display:flex;flex-direction:column;gap:6px;margin-top:8px}',
'.dw-opt{display:flex;align-items:flex-start;gap:8px;width:100%;padding:6px 9px;border:1px solid var(--d-border);border-radius:8px;background:var(--d-card);color:var(--d-fg);text-align:left}',
'.dw-opt.on{background:var(--d-sel);border-color:color-mix(in srgb,var(--d-accent) 55%,transparent)}.dw-opt svg{margin-top:2px;color:var(--d-fg3)}.dw-opt.on svg{color:var(--d-accent)}',
'.dw-opt b{display:block;font:500 12.2px/1.35 var(--d-font)}.dw-opt small{display:block;margin-top:2px;font-size:11px;line-height:1.35;color:var(--d-fg3)}',
'.dw-gate input.ow{box-sizing:border-box;width:100%;margin-top:6px;padding:8.5px 11px;border:1px solid var(--d-border2);border-radius:8px;outline:0;background:var(--d-card);color:var(--d-fg);font:12.5px/1.2 var(--d-font)}.dw-gate input.ow:focus{border:1.5px solid var(--d-accent);padding:8px 10.5px}',
'.dw-gate .gf{display:flex;align-items:center;gap:8px;margin-top:12px}.dw-gate .gf .nt{flex:1;color:var(--d-fg3);font-size:10.5px}',
'.dw-gbtn{padding:6.5px 14px;border:0;border-radius:8px;background:var(--d-pbg);color:var(--d-pfg);font:600 12px/1 var(--d-font)}.dw-gbtn:disabled{opacity:.45}',
'.dw-gbtn.sec{padding:6.5px 11px;background:var(--d-pill);box-shadow:inset 0 0 0 1px var(--d-border);color:var(--d-fg2);font-weight:500}',
'.dw-gbtn.danger{background:var(--d-pill);color:var(--d-red)}',
'.dw-gate .gb{display:flex;flex-wrap:wrap;gap:6px;margin-top:10px}.dw-gate .gb.col{flex-direction:column;align-items:stretch}.dw-gate .gb.col .dw-gbtn{text-align:left}',
// Under a queued prompt: Edit / Send Now.
'.dw-qact{display:inline-flex;gap:10px}.dw-qact button{padding:0;border:0;background:none;color:var(--d-fg2);font:500 11px/1 var(--d-font)}.dw-qact button:hover{color:var(--d-fg)}.dw-qact button:disabled{opacity:.4}',
// The model picker (DeckModelPickerView, laid out as T3 Code's): agents, models, efforts, and a
// bar with Codex's speeds; a fixed size, placed once over the composer's model button.
'.dw-mp{position:absolute;z-index:45;display:flex;flex-direction:column;width:528px;height:372px;border-radius:13px;overflow:hidden;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 14px 40px rgba(0,0,0,.2)}',
'.dw-mp .mpm{flex:1;display:flex;min-height:0}',
'.dw-mp .rail{flex:0 0 46px;display:flex;flex-direction:column;align-items:center;gap:4px;padding:8px 0;background:var(--d-side);border-right:1px solid var(--d-border)}',
'.dw-mp .rail button{display:inline-flex;align-items:center;justify-content:center;width:32px;height:32px;padding:0;border:0;border-radius:8px;background:none;color:var(--d-fg3)}.dw-mp .rail button.on{background:var(--d-sel);color:var(--d-fg)}.dw-mp .rail img{width:22px;height:22px}',
'.dw-mp .ml{flex:0 0 254px;display:flex;flex-direction:column;background:var(--d-canvas);border-right:1px solid var(--d-border);min-width:0}',
'.dw-mp .ms{display:flex;align-items:center;gap:6px;padding:9px 10px;border-bottom:1px solid var(--d-border);color:var(--d-fg3)}.dw-mp .ms input{flex:1;min-width:0;border:0;outline:0;background:none;color:var(--d-fg);font:12px var(--d-font)}',
'.dw-mp .mr{flex:1;overflow-y:auto;padding:5px}.dw-mp .me{padding:14px;color:var(--d-fg3);font-size:12px}',
'.dw-mrow{display:flex;align-items:center;gap:7px;height:30px;padding:0 8px;border-radius:7px;color:var(--d-fg);font-size:12.5px;white-space:nowrap;cursor:default;-webkit-user-select:none;user-select:none}.dw-mrow:hover{background:var(--d-hover)}.dw-mrow.on{background:var(--d-sel)}',
'.dw-mrow img{width:15px;height:15px}.dw-mrow .n{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis}.dw-mrow .tg{color:var(--d-fg3);font-size:10.5px}.dw-mrow svg{color:var(--d-accent)}',
'.dw-mrow .tk{display:none;align-items:center}.dw-mrow.on .tk{display:inline-flex}.dw-mrow .kb{flex:0 0 auto;color:var(--d-fg3);font:500 10.5px/1 var(--d-font)}.dw-mrow .kb:empty{display:none}',
'.dw-mrow.more{color:var(--d-fg2)}.dw-mrow.more svg{color:var(--d-fg3)}',
'.dw-mp .ef{flex:1;display:flex;flex-direction:column;min-width:0}.dw-mp .eh{display:flex;align-items:center;gap:6px;padding:11px 12px 6px;color:var(--d-fg3);font:600 11px/1 var(--d-font)}',
'.dw-mp .eh .mn{margin-left:auto;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-weight:500}.dw-mp .er{flex:1;min-height:0;padding:0 5px 5px;overflow-y:auto}.dw-mp .en{padding:6px 12px;color:var(--d-fg3);font-size:11.5px;line-height:1.4}',
// The bar: Codex's speeds at the left (Standard | ⚡ Fast …), always there so nothing resizes.
'.dw-mp .mpb{flex:0 0 40px;display:flex;align-items:center;gap:8px;padding:0 8px;border-top:1px solid var(--d-border)}.dw-mp .mpb .sp{flex:1}',
'.dw-mp .spd{display:inline-flex;padding:2px;border-radius:8px;background:var(--d-pill)}.dw-mp .spd.off{opacity:.55}',
'.dw-mp .spd button{height:24px;padding:0 10px;border:0;border-radius:6px;background:none;color:var(--d-fg2);font:500 11.5px/1 var(--d-font);white-space:nowrap}.dw-mp .spd button:not(.on):not(:disabled):hover{color:var(--d-fg)}',
'.dw-mp .spd button.on{background:var(--d-raised);color:var(--d-fg);box-shadow:0 0 0 .5px var(--d-border2),0 1px 2px rgba(0,0,0,.08)}',
'.dw-ctl .fz{margin-left:-3px;color:var(--d-amber);font:500 11px/1 var(--d-font)}'
];
var cardsEl0,quotesEl,chipsEl,barEl,plusBtn,ctxEl,modelBtn,permBtn,popEl,handoffEl,planBtn;
var comp={chips:{},quotes:{},hist:{},histAt:null,pop:null,picker:null,handoff:{},info:{},infoAt:{},infoBusy:{},infoFailed:{},catalog:null,catalogAt:0,plan:{},pendingSwitch:{},applied:{},speed:{}};
function chipsOf(p){return comp.chips[p]||(comp.chips[p]=[]);}
function quotesOf(p){return comp.quotes[p]||(comp.quotes[p]=[]);}
function buildFoot(){
  var st=el('style');st.textContent=UI_CSS2.concat(UI_CSS4).join('\n');document.head.appendChild(st);
  footEl=el('div','dw-foot');cardsEl=el('div','dw-cards');handoffEl=el('div');
  compEl=el('div','dw-comp');quotesEl=el('div','dw-quotes');chipsEl=el('div','dw-chips');ta=el('textarea');ta.rows=1;ta.setAttribute('aria-label',T('Message'));
  barEl=el('div','dw-bar');
  plusBtn=el('button','dw-ctl plus');plusBtn.type='button';plusBtn.appendChild(svg('plus',14));setTip(plusBtn,'Reference files or changes, or use commands (or type @ or /)');
  ctxEl=el('span','dw-ctx');modelBtn=el('button','dw-ctl');modelBtn.type='button';setTip(modelBtn,'Switch agent and model · effort and permissions','⇧⌘M');
  permBtn=el('button','dw-ctl dw-perm');permBtn.type='button';sendBtn=el('button','dw-send');sendBtn.type='button';
  agentEl=modelBtn;
  barEl.appendChild(plusBtn);barEl.appendChild(el('span','sp'));barEl.lastChild.style.flex='1';barEl.appendChild(ctxEl);barEl.appendChild(modelBtn);barEl.appendChild(permBtn);
  planBtn=el('button','dw-ctl plan');planBtn.type='button';planBtn.hidden=true;planBtn.appendChild(svg('listrect',11.5));planBtn.appendChild(el('span',null,'Plan'));planBtn.addEventListener('click',togglePlan);barEl.appendChild(planBtn);
  barEl.appendChild(sendBtn);
  compEl.appendChild(quotesEl);compEl.appendChild(chipsEl);compEl.appendChild(ta);compEl.appendChild(barEl);
  stripEl=el('div','dw-strip');
  footEl.appendChild(cardsEl);footEl.appendChild(handoffEl);footEl.appendChild(compEl);footEl.appendChild(stripEl);
  ta.addEventListener('input',function(){if(cur)drafts[cur]=ta.value;comp.histAt=null;autosize();syncSend();completeSoon();});
  ta.addEventListener('keydown',composerKey);
  ta.addEventListener('paste',pasteFiles);
  ta.addEventListener('blur',function(){setTimeout(function(){if(document.activeElement!==ta)closePop();},150);});
  sendBtn.addEventListener('click',function(){if(sendBtn.classList.contains('stop'))stop();else send();});
  plusBtn.addEventListener('click',function(e){var r=plusBtn.getBoundingClientRect();menu(plusMenu(),r.left,r.top-4);});
  modelBtn.addEventListener('click',function(){openPicker();});
  permBtn.addEventListener('click',function(){var r=permBtn.getBoundingClientRect();menu(permMenu(),r.left,r.top-4);});
}
function autosize(){var max=ui.phone?Math.max(88,Math.round((ph.vh||window.innerHeight)*.4)):218,min=ui.phone?44:64;ta.style.height='auto';ta.style.height=Math.min(max,Math.max(min,ta.scrollHeight))+'px';}

// What the server knows of the thread besides its turns: model, effort, context, permission mode,
// branch and changes, its commands (nav deckInfo), read on selection and when the turns change.
function info(){return cur&&comp.info[cur]||{};}
function fetchInfo(pane,force){
  if(!pane||pendingTab(pane))return;var at=comp.infoAt[pane]||0,s=S(pane),k=s.hash+'|'+activityOf(threadOf(pane));
  if(!force&&comp.info[pane]&&comp.info[pane]._k===k&&Date.now()-at<15000)return;
  // One at a time, and not again at once after a failure: asked again at every tick while a folder did
  // not answer, these held all of the browser's connections to the server (user report 2026-12-31).
  if(comp.infoBusy[pane]){if(force)comp.infoBusy[pane]=2;return;}
  if(!force&&comp.infoFailed[pane]&&Date.now()-at<5000)return;
  comp.infoAt[pane]=Date.now();comp.infoBusy[pane]=1;
  function end(failed){var again=comp.infoBusy[pane]===2;comp.infoBusy[pane]=0;comp.infoFailed[pane]=failed;if(again)fetchInfo(pane,true);}
  P.api('POST',{action:'deckInfo',pane:pane}).then(function(j){end(false);j._k=k;comp.info[pane]=j;if(pane===cur){footEl._k=null;renderFootOnly();}}).catch(function(e){end(true);P.log('deck:info',e);});
}
function renderFootOnly(){if(convHidden()){footEl._k=null;return;}var s=cur&&S(cur),th=threadOf(cur),t=s&&s.t;renderFoot(t,t?t.activity:activityOf(th),agentName(t,th),th);}

// ── Under the conversation: goal, the cards that ask, the handoff, the composer ──
function renderFoot(t,a,agent,th){
  if(th)a=inputActivity(cur,a);
  var d=pendingTab(cur),inf=info(),err=cur&&S(cur).sendErr,ho=cur&&comp.handoff[cur];
  var k=JSON.stringify([cur,t&&t.goal_state,t&&t.approval,t&&t.pending_question,agent,a,th&&th.p.icon,th&&th.p.path,!!th,err,d&&[d.agent,d.model,d.effort,d.speed,d.cwd,d.host],inf,ho,qstate[cur]&&[qstate[cur].id,qstate[cur].sent],chipsOf(cur||'').length,quotesOf(cur||'').length,
    screenOf(cur),sideQ[cur],todoOpen,planOpen,chosen[cur],quotesElsewhere().map(function(q){return comp.quotes[q].length;}),comp.plan[cur],comp.pendingSwitch[cur],comp.speed[cur],comp.applied[cur],effortOf(t,th,d,inf),catKey(th,d)]);
  if(footEl._k!==k){
    footEl._k=k;var chat=(sideQ[cur]||[]).slice(-1)[0],keep=chat&&chat.pane?sideChatCard(chat,cur).el:null;
    // Not taken off the page: the field in it would lose the focus.
    Array.prototype.slice.call(cardsEl.childNodes).forEach(function(n){if(n!==keep)n.remove();});if(keep&&keep.parentNode!==cardsEl)cardsEl.appendChild(keep);
    // 继续目标 (DeckStore.resumePausedGoal): Codex's and TRAE's /goal resume, Deck's words for it to
    // the others; the draft, chips and quotes stay.
    var goal=C.goalCard(cur,t&&t.goal_state,{resume:function(){resumeGoal(cur);}});
    if(goal)cardsEl.insertBefore(goal,keep);
    renderScreenCards(t,agent,th,keep);chatCardShown();
    renderHandoff(ho,th);renderChips();renderQuotes();renderQuotesElsewhere();renderPlan(th);
    renderModel(t,th,d,inf);renderPerm(th,inf);renderCtx(inf);renderStrip(th,d,inf,err);
    ta.placeholder=placeholder(a,ho,th,d,inf);
    if(comp.picker)syncPicker();
  }
  syncSend(a);
}
function placeholder(a,ho,th,d,inf){
  if(ho)return (a==='working'?T('Stops the current reply, then '):'')+fmt('Switches this tab to {0} on send; the conversation so far stays',agentTitle(ho.agent,th&&th.s.host));
  if(!d&&a==='working'&&screenOf(cur).app_server)return T('Type a follow-up to steer it live; Esc interrupts');
  var cmds=(inf.commands||[]).length||(d&&slashFor(d.agent).length);
  return T(cmds?'Ask anything. @ references files, / runs commands':'Ask anything. @ references files');
}
function renderStrip(th,d,inf,err){
  stripEl.textContent='';
  var cwd=th?th.p.path:d?d.cwd:'';
  if(d){if(((P.tree()||{}).hosts||[]).length){var hb=el('button','hs');hb.type='button';hb.appendChild(svg(d.host?'server':'laptop',10.5));hb.appendChild(el('span',null,d.host?(hostOf(d.host)||{}).name||d.host:T('This Mac')));
    hb.addEventListener('click',function(e){menu(hostChoicesFor(d),e.clientX,e.clientY);});stripEl.appendChild(hb);}
    var fbtn=el('button','hs'+(d?' fold':''));fbtn.type='button';fbtn.appendChild(svg('folder',12));fbtn.appendChild(el('span',null,shortPath(cwd)||'~'));fbtn.appendChild(svg('chevdown',8));fbtn.addEventListener('click',function(e){folderMenu(d,e.currentTarget.getBoundingClientRect());});stripEl.appendChild(fbtn);}
  else if(cwd){var c=el('span','cwd',shortPath(cwd));c.title=fmt('Click to copy: {0}',cwd);c.addEventListener('click',function(){copy(cwd);toast(T('Folder path copied'));});stripEl.appendChild(c);}
  if(inf.branch){var b=el('span','br');b.style.cursor='default';b.addEventListener('click',function(){openInsp();insp.tab='changes';renderInspector(true);headEl._k=null;renderHead();});b.appendChild(svg('branch',10));b.appendChild(el('span',null,inf.branch));
    if(inf.added||inf.removed){b.appendChild(el('span','ad','+'+(inf.added||0)));b.appendChild(el('span','de','−'+(inf.removed||0)));}stripEl.appendChild(b);}
  // The server's key for why, in words where the page has them.
  if(err)stripEl.appendChild(el('span','e',err));
}
function hostChoicesFor(d){
  return [{label:T('This Mac'),checked:!d.host,run:function(){d.host=null;d.session=d.session&&sessionById(d.session)&&!sessionById(d.session).host?d.session:null;d.cwd=cwdFor(null);if(!d.session)d.sessionName=d.sessionName||randomName();rerenderDraft(d);}}].concat(((P.tree()||{}).hosts||[]).map(function(h){
    return {label:(h.name||h.id)+(h.state==='connected'?'':' ('+T('Offline')+')'),checked:d.host===h.id,disabled:h.state!=='connected',run:function(){d.host=h.id;d.session=null;d.sessionName=d.sessionName||randomName();d.cwd='~';rerenderDraft(d);}};}));
}
function rerenderDraft(d){lastSideKey='';heroHead._k=null;headEl._k=null;footEl._k=null;renderSide();renderHead();renderBody();}
function syncSend(a){
  if(!sendBtn)return;a=a||inputActivity(cur);
  var d=pendingTab(cur),ho=cur&&comp.handoff[cur],has=!!ta.value.trim()||chipsOf(cur||'').length>0;
  var steer=!d&&!ho&&a==='working'&&has&&!!screenOf(cur).app_server;
  var stopNow=!d&&a==='working'&&!has,k=stopNow?'stop':ho?'handoff':steer?'steer':'up';
  if(sendBtn._k!==k){sendBtn._k=k;sendBtn.textContent='';sendBtn.appendChild(svg(k==='handoff'?'arrowsw':k==='steer'?'turnright':k,k==='stop'?12:13.5));sendBtn.classList.toggle('stop',stopNow);sendBtn.classList.toggle('handoff',k==='handoff');
    if(stopNow)setTip(sendBtn,'Interrupt the current task','Esc');else if(ho)setTip(sendBtn,fmt('Switch this tab to {0} and send the message',agentTitle(ho.agent,(threadOf(cur)||{s:{}}).s.host)),'Enter');
    else if(steer)setTip(sendBtn,'Steer: add guidance to the running turn','Enter');else setTip(sendBtn,'Send (Enter) · New line','Shift+Enter');}
  sendBtn.disabled=!cur||(!d&&!threadOf(cur))||(d&&d.launching)||(!stopNow&&!has);
}

// ── The model trigger and its picker ──
function curAgentId(th,d){if(d)return d.agent;var p=th&&th.p;return p&&(p.agent||(AGENT_ICONS[p.icon]&&p.icon))||'';}
function launchId(id){return id==='cursor-agent'?'cursor':id;}
function renderModel(t,th,d,inf){
  modelBtn.textContent='';var id=curAgentId(th,d),ho=cur&&comp.handoff[cur];
  if(ho)id=ho.agent;
  modelBtn.appendChild(agentGlyph(id,15));
  var sw=cur&&comp.pendingSwitch[cur],run=th&&screenOf(cur).running,cm=th&&!ho&&catalogModel(th,curModelName(th,inf));
  var model=ho?ho.modelLabel:d?(d.modelLabel||(launchId(id)==='claude'?'Default':'')):sw&&sw.model?sw.label:cm&&cm.label||run&&run.model||inf.model_label||claudeTitle(inf.model)||(launchId(id)==='claude'?'Default':''),agent=d||ho?agentTitle(launchId(id),d?d.host:th&&th.s.host):agentName(t,th);
  modelBtn.appendChild(el('span','mt',model||agent));
  var eff=ho?ho.effort:effortOf(t,th,d,inf);if(eff)modelBtn.appendChild(el('span','ef',effortWord(eff)));
  // Codex on a faster tier than the standard one: ⚡ after the effort.
  var pc=cur&&(th||d)?pickerCurrent():null;if(pc&&speedPlace(pc)&&speedNow(cur,pc,catalogEntry(pc.kind==='handoff'?catId(null,{host:th&&th.s.host}):catId(th,d),pc.agent,pc.model))!=='default')modelBtn.appendChild(el('span','fz','⚡'));
  if(sw)modelBtn.appendChild(el('span','pd'));
  var who=agentName(t,th);
  if(sw)setTip(modelBtn,fmt('Switches {0} as soon as it is idle',who),'⇧⌘M');
  else if(th&&!d&&!ho&&!switchable(th))setTip(modelBtn,fmt('{0} can’t switch model or effort while it runs; pick another agent’s model in the list',who),'⇧⌘M');
  else setTip(modelBtn,'Switch agent and model · effort and permissions','⇧⌘M');
  modelBtn.classList.toggle('handoff',!!ho);modelBtn.classList.toggle('on',!!comp.picker);
}
// DeckModelPickerView's title for a Claude model id the catalog does not name: "Opus 5.5".
function claudeTitle(m){var x=/^claude-(opus|sonnet|haiku|fable)-(\d+)(?:-(\d{1,2}))?(?:-|$|\[)/.exec(String(m||''));return x?x[1][0].toUpperCase()+x[1].slice(1)+' '+x[2]+(x[3]?'.'+x[3]:''):m||'';}
var EFFORTS={none:'None',minimal:'Minimal',low:'Low',medium:'Medium',high:'High',xhigh:'Extra High',max:'Max',ultra:'Ultra'};
function effortWord(e){return EFFORTS[e]||e;}
var BRAND={claude:'#D97757'};
function agentGlyph(id,size){var g=el('span','dw-aicon'),k=iconFor(id);g.style.cssText='width:'+size+'px;height:'+size+'px;-webkit-mask:url('+P.iconURL(k,true)+') center/contain no-repeat;mask:url('+P.iconURL(k,true)+') center/contain no-repeat;background:'+(BRAND[k]||'var(--d-fg2)');return g;}
function iconFor(id){return {cursor:'cursor-agent',trae:'traex'}[id]||id||'terminal';}
function renderCtx(inf){
  ctxEl.textContent='';var c=inf.context,pct=c&&typeof c.percent==='number';if(!c||!c.used&&!pct){ctxEl.hidden=true;return;}ctxEl.hidden=false;
  // agy counts its own share (against its auto-compaction ceiling): taken as it is.
  var frac=pct?Math.min(1,Math.max(0,c.percent/100)):c.window?Math.min(1,c.used/c.window):.25,r=5.5,len=2*Math.PI*r,box=document.createElement('span');
  box.innerHTML='<svg width="13" height="13" viewBox="0 0 13 13" aria-hidden="true"><circle class="tr" cx="6.5" cy="6.5" r="5.5"/><circle class="fg" cx="6.5" cy="6.5" r="5.5" stroke-dasharray="'+(len*frac).toFixed(2)+' '+len.toFixed(2)+'" transform="rotate(-90 6.5 6.5)" stroke-linecap="round"/></svg>';
  ctxEl.appendChild(box.firstChild);ctxEl.classList.toggle('hot',frac>.85);
  ctxEl.appendChild(el('span',null,pct||c.window?Math.round(frac*100)+'%':tokens(c.used)));
  ctxEl.title=pct?fmt('Context used {0} tokens',tokens(c.used))+' ('+Math.round(frac*100)+'%)':c.window?fmt2('Context used {0} / {1} ({2}%)',tokens(c.used),tokens(c.window),Math.round(frac*100)):fmt('Context used {0} tokens',tokens(c.used));
}
function tokens(n){return n>=1e6?(n/1e6).toFixed(n>=1e7?0:1).replace(/\.0$/,'')+'M':n>=1e3?Math.round(n/1e3)+'K':String(n);}
function fmt2(s,a,b,c){return T(s).replace('{0}',a).replace('{1}',b).replace('{2}',c);}
// Claude Code's permission modes (DeckPermissionModes), switched with Shift-Tab in its terminal.
var PERM_MODES=[['bypass','Bypass','Skips every approval: runs commands and edits files directly'],['auto','Auto mode','Safe actions pass by themselves; only risky ones ask'],
  ['acceptEdits','Accept Edits','Accepts file edits by itself; commands still ask'],['plan','Plan','Researches and plans only, changes no files'],['default','Manual','You confirm every tool call']];
function renderPerm(th,inf){
  var id=curAgentId(th,null);permBtn.hidden=!(th&&id==='claude'&&inf.agent);permBtn.textContent='';if(permBtn.hidden)return;
  var m=PERM_MODES.filter(function(x){return x[0]===inf.permission;})[0];
  permBtn.appendChild(svg(inf.permission==='bypass'?'bolt':m?'shield':'qcircle',11));permBtn.appendChild(el('span',null,m?T(m[1]):T('Mode unknown')));
  permBtn.classList.toggle('bypass',inf.permission==='bypass');permBtn.classList.toggle('unknown',!m);setTip(permBtn,'Switch Claude Code’s permission mode (Shift+Tab)');
}
function permMenu(){
  var inf=info();return [{label:T('Permission mode (from the next turn)'),disabled:true}].concat(PERM_MODES.map(function(m){
    return {label:T(m[1])+' — '+T(m[2]),checked:inf.permission===m[0],run:function(){setPermission(m[0]);}};}));
}
function setPermission(mode){
  var pane=cur;permBtn.disabled=true;permBtn.lastChild&&(permBtn.lastChild.textContent=T('Switching…'));
  P.api('POST',{action:'deckSettings',pane:pane,permission:mode}).then(function(j){comp.info[pane]=Object.assign({},comp.info[pane],{permission:j.permission});footEl._k=null;renderFootOnly();})
    .catch(failToast).then(function(){permBtn.disabled=false;});
}
// A switch of the thread's own model or effort (DeckStore+ModelSwitch): typed (/model, /effort)
// once the agent rests with an empty input; prompts sent meanwhile wait for it, up to 10 minutes.
// agy takes the same two commands as Claude Code.
function switchable(th){return /^(claude|codex|traex|agy)$/.test(launchId(curAgentId(th,null)));}
function applySwitches(){
  Object.keys(comp.pendingSwitch).forEach(function(pane){
    var sw=comp.pendingSwitch[pane],th=threadOf(pane);if(!sw||sw.busy)return;
    if(!th){delete comp.pendingSwitch[pane];return;}
    if(sw.held&&sw.held.length&&Date.now()-sw.held[0].at>600000){var h0=sw.held;delete comp.pendingSwitch[pane];h0.forEach(function(x){x.fail();});footEl._k=null;renderFootOnly();return;}
    // Typed once the agent takes input: idle, or its own turn over with only background work left.
    // Claude Code's reasoning level alone also goes into its running turn when a prompt waits for
    // it: it sets /effort at once and queues the prompt typed after it (switchGoesIntoTheTurn).
    var a=inputActivity(pane),into=a==='working'&&!!(sw.held&&sw.held.length)&&launchId(curAgentId(th,null))==='claude'&&!sw.model&&!!sw.effort;
    if(a==='waiting_for_user'||a==='working'&&!into)return;
    var body={action:'deckSettings',pane:pane};if(sw.model)body.model=sw.model;if(sw.effort)body.effort=sw.effort;if(into)body.intoTurn=true;
    // Codex and TRAE set a reasoning level with /model <model> --reasoning=…: an effort alone names
    // the model they are on (without one the server types /model default, another model).
    if(!sw.model&&sw.effort&&/^(codex|traex)$/.test(launchId(curAgentId(th,null)))){var onM=catalogModel(th,appliedModel(th,comp.info[pane]||{}));if(onM)body.model=onM.id;}
    sw.busy=true;
    P.api('POST',body).then(function(){
      // A pick made while this one was typed waits for the next tick.
      if(comp.pendingSwitch[pane]===sw)delete comp.pendingSwitch[pane];
      var ap0=comp.applied[pane],fresh=ap0&&Date.now()-ap0.at<20000;
      comp.applied[pane]={model:sw.model||(fresh?ap0.model:null),effort:sw.effort||(fresh&&!sw.model?ap0.effort:null),at:Date.now()};
      comp.info[pane]=Object.assign({},comp.info[pane],sw.model?{model:sw.model==='default'?null:sw.model,model_label:sw.label}:{},sw.effort?{effort:sw.effort}:{});
      (comp.picked=comp.picked||{})[pane]={effort:sw.effort,after:lastTurn(S(pane).t)};
      // The commands are typed; the prompts go after them.
      setTimeout(function(){(sw.held||[]).forEach(function(x){x.go();});},600);
      if(pane===cur){footEl._k=null;renderFootOnly();}
    }).catch(function(e){
      // Busy: tried again on a later tick (by a newer pick, when one replaced it, with its prompts).
      sw.busy=false;var nw=comp.pendingSwitch[pane];if(refusedFor(e,'busy')){if(nw===sw)return;if(nw){nw.held=(sw.held||[]).concat(nw.held||[]);return;}}
      if(comp.pendingSwitch[pane]===sw)delete comp.pendingSwitch[pane];(sw.held||[]).forEach(function(x){x.fail();});
      toast(fmt('Switching the model failed: {0}',G._wbWhy(e,BUSY_AGENT())),true);if(pane===cur){footEl._k=null;renderFootOnly();}
    });
  });
}
function lastTurn(t){var turns=t&&t.turns||[];return turns.length?turns[turns.length-1].id:null;}
// What the thread runs: Codex's footer or agy's status line, else the server's reading of the log.
function runningModel(th,inf){var r=screenOf(th&&th.p.id).running;return r&&r.model||inf.model||'';}
// The effort shown by the model (DeckStore.effectiveComposerEffort): a pending pick, Codex's footer,
// Claude's latest answer (or a newer pick), reconciled to the model's own levels.
function effortOf(t,th,d,inf,noPending){
  if(d)return d.effort||null;if(!th)return null;
  var pane=th.p.id,id=launchId(curAgentId(th,null)),sw=noPending?null:comp.pendingSwitch[pane],r=screenOf(pane).running,ap=comp.applied[pane],cur0=null;
  if(sw&&sw.effort)cur0=sw.effort;
  // One just typed: the screen shows it a moment later.
  else if(ap&&ap.effort&&Date.now()-ap.at<20000)cur0=ap.effort;
  else if(r&&r.effort)cur0=r.effort;
  else if(id==='claude'){var turns=t&&t.turns||[],pk=comp.picked&&comp.picked[pane];for(var i=turns.length-1;i>=0;i--){if(turns[i].effort){cur0=turns[i].effort;break;}}
    if(pk&&pk.effort&&(!cur0||pk.after===lastTurn(t)))cur0=pk.effort;
    // None in the turns (a remote host's older log): what its server reads.
    if(!cur0)cur0=inf.effort||null;}
  else cur0=inf.effort||null;
  var m=catalogModel(th,noPending?appliedModel(th,inf):curModelName(th,inf));
  if(!m)return cur0;if(!m.efforts||!m.efforts.length)return null;
  if(cur0){var hit=m.efforts.filter(function(e){return e.toLowerCase()===String(cur0).toLowerCase();})[0];if(hit)return hit;}
  return m.default_effort&&m.efforts.indexOf(m.default_effort)>=0?m.default_effort:m.efforts[0];
}
function catKey(th,d){var c=comp.catalog&&comp.catalog[catId(th,d)];return c?c.at:0;}
// Which catalog a thread or draft reads: its host's; a Codex conversation's own, whose models are
// those of the provider it was started on, not of the one the config names now.
function catId(th,d){var host=(d?d.host:th&&th.s.host)||'local';return th&&!d&&launchId(curAgentId(th,null))==='codex'?host+'|'+th.p.id:host;}
// The catalog's entry of `model` for the thread's agent (its default when none is named).
function catalogModel(th,model){
  var key=catId(th),c=comp.catalog&&comp.catalog[key];if(!c){comp.catTried=comp.catTried||{};if(!comp.catTried[key]){comp.catTried[key]=1;catalog(key).then(function(){footEl._k=null;renderFootOnly();});}return null;}
  var a=(c.agents||[]).filter(function(x){return x.id===launchId(curAgentId(th,null));})[0];if(!a||!a.models||!a.models.length)return null;
  var low=String(model||'').toLowerCase();if(!low)return a.models.filter(function(m){return m.is_default;})[0]||null;
  // The same id, else the longest id the name starts with (gpt-x11 is not gpt-x1), else the
  // shortest one that starts with the name.
  var best=null,rank=0;a.models.forEach(function(m){var id=m.id.toLowerCase(),r=id===low?3e6:low.indexOf(id)===0?2e6+id.length:id.indexOf(low)===0?1e6-id.length:0;if(r>rank){rank=r;best=m;}});
  return best||modelTitled(a.models,model);
}
// agy's status line names its model by title ("Gemini Neon"): the one entry with that label,
// its effort left out ("Gemini Neon (High)"), else the one with the same words but a version
// number ("Gemini 4 Neon") (DeckRunningModel.antigravityCatalogEntry).
function modelTitled(models,name){
  var EFF=/\s*[(\[](none|minimal|low|medium|high|xhigh|x-high|extra high|extra|max|ultra)[)\]]\s*$/i;
  function words(s){return String(s||'').replace(EFF,'').toLowerCase().replace(/[^a-z0-9.]+/g,' ').trim();}
  function bare(s){return s.split(' ').filter(function(w){return !/^\d+(\.\d+)?$/.test(w);}).join(' ');}
  var w=words(name);if(!w)return null;
  var hits=models.filter(function(m){return words(m.label)===w;});
  if(!hits.length){var b=bare(w);hits=models.filter(function(m){return bare(words(m.label))===b;});}
  return hits.length===1?hits[0]:null;
}
// The catalog of agents and models (agent.catalog through nav deckCatalog), kept a minute.
function catalogRequest(key,refresh){var k=key.split('|');return {action:'deckCatalog',host:k[0]==='local'?undefined:k[0],pane:k[1],refresh:refresh};}
function catalog(key){
  var host=key.split('|')[0];comp.catalog=comp.catalog||{};var c=comp.catalog[key];if(host==='local')host='';
  if(c&&(c.models||Date.now()-c.at<60000))return Promise.resolve(c);
  return P.api('POST',catalogRequest(key)).then(function(j){j.at=Date.now();comp.catalog[key]=j;return j;}).catch(function(e){P.log('deck:catalog',e);return {agents:agentsFor(host).map(function(a){return {id:a.id,title:a.title,models:[]};}),at:Date.now()};});
}
// ── The picker (DeckModelPickerView, laid out as T3 Code's): favourites and agents at the left,
// the models, the chosen model's reasoning levels, and a bar with Codex's speeds. A pick takes
// effect at once and the picker stays; a click outside it, Esc or the model button closes it.
// It is placed once when it opens, at a fixed size, and updated in place: the list keeps its
// scroll across picks, stars and a catalog read again. The right column and the bar follow the
// current selection, never the row under the pointer (hover only highlights).
var IS_MAC=/Mac|iPhone|iPad|iPod/.test((typeof navigator!=='undefined'&&(navigator.platform||navigator.userAgent))||'');
var MP_W=528,MP_H=372;
function favModels(){return LS.get('fugue.deck.favoriteModels.v1',[]);}
function fkey(a,m){return a.id+'::'+(m.id||'');}
function modelsOf(a){return a.models&&a.models.length?a.models:[{id:'',label:fmt('{0} (CLI default)',a.title),is_default:true}];}
function pickerAgents(pk){var th=threadOf(cur),d=pendingTab(cur);return (pk.cat&&pk.cat.agents)||agentsFor(d?d.host:th&&th.s.host).map(function(a){return {id:a.id,title:a.title,models:[]};});}
// The model the thread is on, for the picker: a switch waiting, one just typed (the screen shows
// it a moment later), else what it runs.
function curModelName(th,inf){var sw=th&&comp.pendingSwitch[th.p.id];if(sw&&sw.model)return sw.model==='default'?'':sw.model;return appliedModel(th,inf);}
function appliedModel(th,inf){var ap=th&&comp.applied[th.p.id];if(ap&&ap.model&&Date.now()-ap.at<20000)return ap.model==='default'?'':ap.model;return runningModel(th,inf);}
// What is chosen now: the draft's, a staged handoff's, else the thread's own model and effort.
function pickerCurrent(){
  var th=threadOf(cur),d=pendingTab(cur),inf=info(),ho=cur&&comp.handoff[cur];
  if(d)return {kind:'draft',agent:launchId(d.agent),model:d.model||'',effort:d.effort||null};
  if(ho)return {kind:'handoff',agent:ho.agent,model:ho.model||'',effort:ho.effort||null};
  var name=curModelName(th,inf),cm=catalogModel(th,name);
  return {kind:'thread',agent:launchId(curAgentId(th,null)),model:cm?cm.id:name||'',effort:effortOf(S(cur).t,th,null,inf)};
}
// The catalog's entry of the current selection (the agent's default model when none is named).
function pickerSel(pk){
  var c=pickerCurrent(),a=pickerAgents(pk).filter(function(x){return x.id===c.agent;})[0]||null,ms=a?modelsOf(a):[],low=String(c.model||'').toLowerCase();
  var m=ms.filter(function(x){return (x.id||'').toLowerCase()===low;})[0]||(low?null:ms.filter(function(x){return x.is_default;})[0])||null;
  return {c:c,a:a,m:m};
}
function catalogEntry(key,agent,model){
  var c=comp.catalog&&comp.catalog[key],a=c&&(c.agents||[]).filter(function(x){return x.id===agent;})[0];if(!a||!a.models)return null;
  return a.models.filter(function(m){return m.id===(model||'');})[0]||(!model?a.models.filter(function(m){return m.is_default;})[0]:null)||null;
}
// Codex's speed (its service tier): for a Codex draft or handoff, and a Codex thread on the
// server's app-server ('on'); a Codex thread elsewhere can't take it ('off'); none for others.
function speedPlace(c){if(!c||c.agent!=='codex')return null;if(c.kind!=='thread')return 'on';return screenOf(cur).app_server?'on':'off';}
// The speed in effect: the draft's or handoff's; for a thread a pick the page holds until the
// thread reports it, else the thread's own (app_server.service_tier), else the model's default; for
// a Codex not on the app-server what its terminal and log say (deckScreen's service_tier).
// A tier the model does not offer is the standard one.
function speedNow(pane,c,m){
  var d=pendingTab(pane),ho=comp.handoff[pane],id;
  if(c.kind==='draft')id=d&&d.speed;else if(c.kind==='handoff')id=ho&&ho.speed;
  else if(!screenOf(pane).app_server)id=screenOf(pane).service_tier;
  else{var as=screenOf(pane).app_server,held=comp.speed[pane];
    if(held&&as.service_tier===held.id){delete comp.speed[pane];held=null;}
    id=held?held.id:as.service_tier||m&&m.default_speed;}
  id=id||'default';
  if(id!=='default'&&!(m&&(m.speeds||[]).some(function(s){return s.id===id;})))id='default';
  return id;
}
// The speed a prompt to the thread carries (app_server.prompt {speed}): the pick the page holds,
// or the standard one when the thread is on a tier its model no longer offers.
function speedToSend(pane){
  var th=threadOf(pane);if(!th||launchId(curAgentId(th,null))!=='codex')return undefined;
  var as=screenOf(pane).app_server;if(!as)return undefined;
  var want=speedNow(pane,{kind:'thread'},catalogModel(th,curModelName(th,comp.info[pane]||{})));
  return comp.speed[pane]||as.service_tier&&as.service_tier!==want?want:undefined;
}
// A new conversation's speed (deckLaunch {speed}): a Codex draft's or handoff's tier.
function launchSpeed(pane,kind,host,agent,model){
  if(launchId(agent)!=='codex')return undefined;var id=speedNow(pane,{kind:kind},catalogEntry(host||'local','codex',model));return id==='default'?undefined:id;
}
function openPicker(){
  if(comp.picker){closePicker();return;}
  if(!cur)return;
  var th=threadOf(cur),d=pendingTab(cur),host=d?d.host:th&&th.s.host,box=el('div','dw-mp');
  var key=catId(th,d),pk=comp.picker={box:box,pane:cur,host:host,key:key,agent:launchId((comp.handoff[cur]&&comp.handoff[cur].agent)||curAgentId(th,d)),q:'',more:false,favSnap:favModels(),cat:comp.catalog&&comp.catalog[key]||null};
  buildPicker(pk);
  if(ui.phone){
    // On a phone a bottom sheet of a fixed height: agents in a row, the models, the efforts and
    // speeds as chips. Done, a drag down or a tap on the scrim closes it.
    var bs=bottomSheet(T('Model and Effort'),function(){if(pk.bs===bs){pk.bs=null;if(comp.picker===pk)closePicker();}});
    bs.box.classList.add('mp');bs.box.appendChild(box);pk.bs=bs;
    if(document.activeElement===ta)ta.blur();
  }else{
    root.appendChild(box);
    var r=modelBtn.getBoundingClientRect(),rr=root.getBoundingClientRect(),left=Math.max(8,Math.min(rr.width-MP_W-8,r.right-rr.left-MP_W)),top=r.top-rr.top-6-MP_H;
    if(top<8)top=Math.max(8,Math.min(rr.height-MP_H-8,r.bottom-rr.top+6));
    box.style.left=Math.round(left)+'px';box.style.top=Math.round(top)+'px';
    setTimeout(function(){if(comp.picker===pk){document.addEventListener('mousedown',pickerAway,true);G.addEventListener('resize',pickerResized);}},0);
    try{pk.inp.focus({preventScroll:true});}catch(_e){P.log('deck:picker',_e);}
  }
  modelBtn.classList.add('on');
  syncPicker(true);
  catalog(key).then(function(c){if(comp.picker===pk){pk.cat=c;syncPicker(!pk.scrolled);}});
}
function pickerAway(e){var pk=comp.picker;if(pk&&!pk.box.contains(e.target)&&!modelBtn.contains(e.target)&&!(e.target.closest&&e.target.closest('.mk-menu')))closePicker();}
function pickerResized(){if(comp.picker&&!ui.phone)closePicker();}
function closePicker(){
  var pk=comp.picker;if(!pk)return;comp.picker=null;pk.box.remove();
  if(pk.bs){var bs=pk.bs;pk.bs=null;bs.close();}
  document.removeEventListener('mousedown',pickerAway,true);G.removeEventListener('resize',pickerResized);modelBtn.classList.remove('on');focusComposer();
}
// The parts, made once: rail | search and list | efforts, and the bar under them.
function buildPicker(pk){
  var box=pk.box,main=el('div','mpm'),rail=el('div','rail'),ml=el('div','ml'),ms=el('div','ms'),inp=el('input'),mr=el('div','mr'),ef=el('div','ef'),eh=el('div','eh'),er=el('div','er'),bar=el('div','mpb'),spd=el('div','spd'),pm=el('div','pm');
  inp.placeholder=T('Search all models…');inp.setAttribute('aria-label',T('Search all models…'));ms.appendChild(svg('search',11));ms.appendChild(inp);
  // Refresh: the CLIs asked for their models again (agent.catalog {refresh}).
  var rf=el('button','rf');rf.type='button';rf.appendChild(svg('reload',11));setTip(rf,'Refresh the list of models this Mac’s CLIs offer');rf.setAttribute('aria-label',T('Refresh the model list'));
  rf.addEventListener('click',function(){if(pk.refreshing)return;pk.refreshing=true;rf.classList.add('busy');
    P.api('POST',catalogRequest(pk.key,true)).then(function(j){j.at=Date.now();comp.catalog=comp.catalog||{};comp.catalog[pk.key]=j;if(comp.picker===pk)pk.cat=j;})
      .catch(failToast).then(function(){pk.refreshing=false;rf.classList.remove('busy');if(comp.picker===pk)syncPicker();footEl._k=null;renderFootOnly();});});
  ms.appendChild(rf);ml.appendChild(ms);ml.appendChild(mr);
  ef.appendChild(eh);ef.appendChild(er);
  main.appendChild(rail);main.appendChild(ml);main.appendChild(ef);box.appendChild(main);
  bar.appendChild(spd);bar.appendChild(el('span','sp'));bar.appendChild(pm);box.appendChild(bar);
  inp.addEventListener('input',function(){pk.q=inp.value;pk.favSnap=favModels();mr.scrollTop=0;syncPicker();});
  inp.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Escape'){e.preventDefault();closePicker();}});
  mr.addEventListener('scroll',function(){pk.scrolled=true;},{passive:true});
  // A click on a row or button leaves the focus in the search field (typing goes on searching).
  if(!ui.phone)box.addEventListener('mousedown',function(e){if(e.target.closest&&e.target.closest('.dw-mrow,button')&&!e.target.closest('input'))e.preventDefault();});
  Object.assign(pk,{rail:rail,inp:inp,mr:mr,ef:ef,eh:eh,er:er,spd:spd,pm:pm,rf:rf});
}
// The rows the list shows: the rail's agent (or the favourites), starred ones first, all agents
// while searching. Collapsed behind "Show more": models the CLI marks hidden and, past eight, the
// rest. The order is the one at open (or at the last search or tab change), so a star toggled
// does not move rows under the pointer.
function pickerRows(pk,agents,selKey){
  var q=pk.q.trim().toLowerCase(),fav=pk.agent==='*fav',snap=pk.favSnap,rows=[];
  agents.forEach(function(a){if(!q&&!fav&&a.id!==pk.agent)return;modelsOf(a).forEach(function(m){
    var k=fkey(a,m);if(q&&(m.label+' '+m.id+' '+a.title).toLowerCase().indexOf(q)<0)return;if(!q&&fav&&snap.indexOf(k)<0)return;rows.push({a:a,m:m,k:k});});});
  if(!q&&!fav)rows=rows.filter(function(x){return snap.indexOf(x.k)>=0;}).concat(rows.filter(function(x){return snap.indexOf(x.k)<0;}));
  var rest=0;
  if(!q&&!pk.more){
    var shown=[],n=0;rows.forEach(function(x){var keep=!x.m.hidden&&n<8;if(keep)n++;if(keep||x.k===selKey)shown.push(x);else rest++;});rows=shown;
  }
  return {rows:rows,rest:rest};
}
function syncPicker(reveal){
  var pk=comp.picker;if(!pk)return;
  var th=threadOf(cur),d=pendingTab(cur),inf=info(),agents=pickerAgents(pk),sel=pickerSel(pk),c=sel.c,selKey=sel.a&&sel.m?fkey(sel.a,sel.m):'';
  if(!pk.agent)pk.agent=c.agent;
  // Rail: made again only when the agents change; the selected one marked.
  var rk=agents.map(function(a){return a.id;}).join(',');
  if(pk.railKey!==rk){pk.railKey=rk;pk.rail.textContent='';
    var fv=el('button','fav');fv.type='button';fv.setAttribute('data-id','*fav');setTip(fv,'Favourite Models');fv.addEventListener('click',function(){railPick(pk,'*fav');});pk.rail.appendChild(fv);pk.rail.appendChild(el('span','sep'));
    agents.forEach(function(a){var b=el('button');b.type='button';b.setAttribute('data-id',a.id);var im=document.createElement('img');im.alt='';im.src=tileURL(iconFor(a.id));b.appendChild(im);b.title=a.title;
      b.addEventListener('click',function(){railPick(pk,a.id);});pk.rail.appendChild(b);});}
  Array.prototype.forEach.call(pk.rail.querySelectorAll('button'),function(b){var on=b.getAttribute('data-id')===pk.agent;b.classList.toggle('on',on);
    if(b.classList.contains('fav')&&b._on!==on){b._on=on;b.textContent='';b.appendChild(svg(on?'starfill':'star',13));}});
  // List: made again only when its rows change, keeping its scroll; else marked in place.
  var lr=pickerRows(pk,agents,selKey),q=pk.q.trim(),fav=pk.agent==='*fav',favs=favModels(),locked=th&&!d&&!switchable(th),own=c.agent;
  var lk=JSON.stringify([lr.rows.map(function(x){return x.k+'|'+(x.m.label||'')+'|'+(x.m.is_default?1:0);}),lr.rest,!!q||fav,!!pk.cat]);
  if(pk.listKey!==lk){pk.listKey=lk;var top=pk.mr.scrollTop;pk.mr.textContent='';
    if(!lr.rows.length){var em=el('div','me');if(fav&&!q){em.appendChild(svg('star',18));em.appendChild(el('div',null,T('No favourite models yet; click a star to add one')));}else{if(pk.cat)em.appendChild(svg('search',18));em.appendChild(el('div',null,T(pk.cat?'No matching model':'Loading…')));}pk.mr.appendChild(em);}
    lr.rows.forEach(function(x){
      var row=el('div','dw-mrow');row.setAttribute('data-k',x.k);row._x=x;
      var im=document.createElement('img');im.alt='';im.src=tileURL(iconFor(x.a.id));row.appendChild(im);
      row.appendChild(el('span','n',x.m.label||x.m.id));var tk=el('span','tk');tk.appendChild(svg('tick',11));row.appendChild(tk);
      row.appendChild(el('span','tg',q||fav?x.a.title:x.m.is_default?T('Default'):''));
      var st=el('button','st');st.type='button';st.addEventListener('click',function(e){e.stopPropagation();var f=favModels(),i=f.indexOf(x.k);if(i>=0)f.splice(i,1);else f.push(x.k);LS.set('fugue.deck.favoriteModels.v1',f);syncPicker();});row.appendChild(st);
      row.appendChild(el('span','kb'));
      row.addEventListener('click',function(){if(!row.classList.contains('off'))pickModel(x.a,x.m,null);});
      pk.mr.appendChild(row);
    });
    if(lr.rest){var more=el('div','dw-mrow more');more.appendChild(svg('chevdown',9));more.appendChild(el('span','n',T('Show more')));more.appendChild(el('span','tg',String(lr.rest)));
      more.addEventListener('click',function(){pk.more=true;syncPicker();});pk.mr.appendChild(more);}
    pk.mr.scrollTop=top;}
  var n=0;
  Array.prototype.forEach.call(pk.mr.querySelectorAll('.dw-mrow[data-k]'),function(row){
    var x=row._x,on=x.k===selKey,off=locked&&x.a.id===own&&!on,star=favs.indexOf(x.k)>=0;n++;
    row.classList.toggle('on',on);row.classList.toggle('off',off);
    var st=row.querySelector('.st');if(st._on!==star){st._on=star;st.classList.toggle('on',star);st.textContent='';st.appendChild(svg(star?'starfill':'star',11));setTip(st,star?'Remove from Favourites':'Add to Favourites');}
    var kb=row.querySelector('.kb'),key=!ui.phone&&n<=9?(IS_MAC?'⌘':'Ctrl+')+n:'';if(kb.textContent!==key)kb.textContent=key;
    if(off&&!row._tip){row._tip=1;setTip(row,fmt('{0} can’t switch model or effort while it runs; pick another agent’s model in the list',agentName(S(cur).t,th)));}
  });
  if(reveal){var o=pk.mr.querySelector('.dw-mrow.on');if(o&&o.scrollIntoView)o.scrollIntoView({block:'nearest'});pk.mr.scrollLeft=0;}
  // Efforts: the current selection's model, its levels; picked at once.
  var m=sel.m,list=m&&m.efforts||[],ek=JSON.stringify([selKey,list,c.effort,m&&m.default_effort,locked&&c.kind==='thread']);
  if(pk.effKey!==ek){pk.effKey=ek;var etop=pk.er.scrollTop;pk.eh.textContent='';pk.er.textContent='';
    pk.eh.appendChild(el('span',null,T('Reasoning effort')));if(m)pk.eh.appendChild(el('span','mn',m.label||m.id||''));
    if(!list.length)pk.er.appendChild(el('div','en',T(m?'This model has no extra effort levels':'The current model uses its default reasoning')));
    var eff=list.filter(function(e){return String(e).toLowerCase()===String(c.effort||'').toLowerCase();})[0]||(m&&m.default_effort&&list.indexOf(m.default_effort)>=0?m.default_effort:null);
    list.forEach(function(e){var on=e===eff,row=el('div','dw-mrow'+(on?' on':''));row.setAttribute('data-effort',e);row.appendChild(el('span','n',effortWord(e)));if(e===m.default_effort)row.appendChild(el('span','tg',T('Default')));var tk=el('span','tk');tk.appendChild(svg('tick',11));row.appendChild(tk);
      row.addEventListener('click',function(){pickModel(sel.a,m,e);});pk.er.appendChild(row);});
    pk.er.scrollTop=etop;}
  // The bar: Codex's speeds for the selection (Standard and each tier its model offers).
  var place=speedPlace(c),speeds=m&&m.speeds||[],now=place?speedNow(cur,c,m):'default',sk=JSON.stringify([place,speeds,now]);
  if(pk.speedKey!==sk){pk.speedKey=sk;pk.spd.textContent='';
    var showIt=!!place&&speeds.length>0;pk.spd.style.visibility=showIt?'':'hidden';pk.spd.classList.toggle('off',place==='off');
    if(showIt){pk.spd.setAttribute('role','radiogroup');pk.spd.setAttribute('aria-label',T('Speed'));
      [{id:'default',name:T('Standard'),description:''}].concat(speeds).forEach(function(s,i){
        var b=el('button',s.id===now?'on':'');b.type='button';b.setAttribute('data-speed',s.id);b.setAttribute('role','radio');b.setAttribute('aria-checked',s.id===now?'true':'false');
        b.appendChild(el('span',null,(i?new Array(i+1).join('⚡')+' ':'')+(s.name||s.id)));
        if(place==='off'){b.disabled=true;setTip(b,'Speed needs Codex on Fugue’s app-server; this tab runs Codex on its own');}
        else if(s.description)b.title=s.description;
        b.addEventListener('click',function(){if(place==='on')pickSpeed(c,m,s.id);});pk.spd.appendChild(b);});}}
}
function railPick(pk,id){if(pk.agent===id)return;pk.agent=id;pk.favSnap=favModels();pk.more=false;pk.mr.scrollTop=0;syncPicker();var o=pk.mr.querySelector('.dw-mrow.on');if(o&&o.scrollIntoView)o.scrollIntoView({block:'nearest'});}
// ⌘1–⌘9 (Ctrl on other systems) while the picker is open: the list's nth row.
function pickNth(n){var pk=comp.picker;if(!pk)return;var row=pk.mr.querySelectorAll('.dw-mrow[data-k]')[n-1];if(row&&!row.classList.contains('off'))pickModel(row._x.a,row._x.m,null);}
function pickSpeed(c,m,id){
  var pane=cur,d=pendingTab(pane),ho=comp.handoff[pane];if(!pane)return;
  if(c.kind==='draft'&&d)d.speed=id;
  else if(c.kind==='handoff'&&ho)ho.speed=id;
  else if(c.kind==='thread'){var as=screenOf(pane).app_server||{};if((as.service_tier||(m&&m.default_speed)||'default')===id&&!comp.speed[pane])return;comp.speed[pane]={id:id,at:Date.now()};}
  syncPicker();footEl._k=null;renderFootOnly();
}
// A pick: a draft takes it; the thread's own agent types /model (and /effort) when idle; another
// agent's model stages a handoff (DeckStore.pendingAgentSwitch). The picker stays open.
function pickModel(a,m,effort){
  var th=threadOf(cur),d=pendingTab(cur),inf=info(),mid=m.id||null,has=function(e){return !!e&&(m.efforts||[]).indexOf(e)>=0;};
  // A tier the new model does not offer goes back to the standard one.
  function fitSpeed(sp){return sp&&sp!=='default'&&!(m.speeds||[]).some(function(s){return s.id===sp;})?'default':sp;}
  if(d){d.effort=effort||(d.agent===a.id&&d.model===mid?d.effort:has(d.effort)?d.effort:null);d.agent=a.id;d.model=mid;d.modelLabel=mid?m.label:'';d.speed=fitSpeed(d.speed);LS.set('fugue.deck.agent',a.id);}
  else if(th&&a.id!==launchId(curAgentId(th,null))){var h0=comp.handoff[cur],same=h0&&h0.agent===a.id;
    comp.handoff[cur]={agent:a.id,model:mid,modelLabel:mid?m.label:'',effort:effort||(same&&h0.model===mid?h0.effort:same&&has(h0.effort)?h0.effort:null),carry:h0?h0.carry:true,speed:same?fitSpeed(h0.speed):undefined};}
  else if(th){
    delete comp.handoff[cur];
    // Against what the agent runs (a switch being typed or typed a moment ago included): its own
    // model again cancels a waiting switch's model, so no second /model is typed.
    var pane=cur,old=comp.pendingSwitch[pane],run=old&&old.busy&&old.model?(old.model==='default'?'':old.model):appliedModel(th,inf),rm=catalogModel(th,run),onRun=(m.id||'')===(rm?rm.id:run||'');
    var model=onRun?null:mid||'default',eff=effort||(old&&!old.busy&&old.effort&&(!model||has(old.effort))?old.effort:null);
    if(eff&&!model&&eff===effortOf(S(pane).t,th,null,inf,true))eff=null;
    if(old&&old.busy){if(model||eff)comp.pendingSwitch[pane]={model:model,effort:eff,label:m.label||m.id,held:[],at:Date.now()};}
    else if(model||eff){comp.pendingSwitch[pane]={model:model,effort:eff,label:m.label||m.id,held:old&&old.held||[],at:Date.now()};applySwitches();}
    else if(old){delete comp.pendingSwitch[pane];(old.held||[]).forEach(function(x){x.go();});}
    // A held speed the new model lacks becomes the standard one (a thread's own tier the same:
    // speedToSend asks for the standard one with the next prompt).
    if(comp.speed[pane])comp.speed[pane].id=fitSpeed(comp.speed[pane].id);
  }
  footEl._k=null;headEl._k=null;renderFootOnly();if(d){renderHead();if(ui.phone)rerenderDraft(d);}
  syncPicker();
}
function renderHandoff(ho,th){
  handoffEl.textContent='';handoffEl.className=ho?'dw-handoff':'';if(!ho||!th)return;
  var cap=el('span','cap');cap.appendChild(svg('arrowsw',11));cap.appendChild(el('span',null,T('Context handoff')));
  var a=document.createElement('img');a.alt='';a.src=tileURL(th.p.icon);cap.appendChild(a);cap.appendChild(el('span',null,agentName(S(cur).t,th)));cap.appendChild(svg('right',9));
  var b=document.createElement('img');b.alt='';b.src=tileURL(iconFor(ho.agent));cap.appendChild(b);cap.appendChild(el('span',null,agentTitle(ho.agent,th.s.host)));cap.appendChild(el('span',null,'·'));
  var lb=el('label');lb.appendChild(svg(ho.carry?'sqcheck':'sq',11));lb.appendChild(el('span',null,T('Carry a summary')));lb.addEventListener('click',function(){ho.carry=!ho.carry;footEl._k=null;renderFootOnly();});cap.appendChild(lb);
  var x=el('button');x.type='button';x.appendChild(svg('xmark',10));setTip(x,fmt('Cancel the switch and keep using {0}',agentName(S(cur).t,th)));x.addEventListener('click',cancelHandoff);cap.appendChild(x);
  handoffEl.appendChild(cap);
}
// Plan (DeckComposerView's toggle): a thread on the server's app-server starts its next turns in
// Plan collaboration mode (app_server.prompt {plan}).
function togglePlan(){if(!cur)return;comp.plan[cur]=!comp.plan[cur];footEl._k=null;renderFootOnly();}
function renderPlan(th){
  var show=!!(th&&!pendingTab(cur)&&screenOf(cur).app_server);planBtn.hidden=!show;if(!show)return;var onNow=!!comp.plan[cur];
  planBtn.classList.toggle('on',onNow);setTip(planBtn,onNow?'Plan collaboration mode is on (plans only, changes nothing directly)':'Turn on Plan collaboration mode');
}
function cancelHandoff(){if(cur&&comp.handoff[cur]){delete comp.handoff[cur];footEl._k=null;renderFootOnly();}}
// The handoff prompt (DeckHandoffPrompt / DeckStore.buildHandoffPrompt): English, whatever the
// page's language (user decision 2026-12-19), in DeckHandoffPrompt's format: the header (": title"
// only with one), the line naming the conversation and the note only with its id or log.
function handoffPrompt(th,text,carry){
  var s=S(cur),t=s.t,inf=info(),from=agentName(t,th),title=String(th.tab.title||'').trim();if(!carry)return text;
  var lines=[C.handoffHead+from+(title?': '+title:'')+']'];
  var meta=[];if(t&&t.conversation_id)meta.push('Conversation ID: '+t.conversation_id);if(t&&t.source_path)meta.push('Full log: '+t.source_path);
  if(meta.length){lines.push(['Previous agent: '+from].concat(meta).join(' · '));lines.push('Below is a summary of the last few turns. If you need more context, read the conversation identified above.');}
  var turns=t?t.turns.filter(function(x){return x.kind==='user'||x.kind==='assistant';}).slice(-8):[];
  turns.forEach(function(x){var v=String(x.text||'').trim();if(!v)return;if(v.length>420)v=v.slice(0,420)+'…';lines.push((x.kind==='user'?'User: ':'Assistant: ')+v);});
  lines.push('');lines.push(C.handoffMark);lines.push(text);return lines.join('\n');
}

// ── The + menu, chips and quotes ──
// DeckComposerView's + menu: changed files only when there are some (40 at most), commands only
// for an agent that has them, and not over a draft being typed.
function plusMenu(){
  var inf=info(),changed=inf.changed||[],empty=!ta.value.trim(),th=threadOf(cur),d=pendingTab(cur);
  var cmds=(inf.commands||[]).length||(d&&slashFor(d.agent).length),none=!takesFiles(th,d);
  function it(g,label,run,extra){return Object.assign({icon:svg(g,13),label:T(label),run:run},extra||{});}
  var refs=changed.slice(0,40).map(function(f){return {label:f,run:function(){addRef(f,false);}};});
  if(changed.length)refs.unshift({label:fmt('Reference all ({0})',changed.length),run:function(){changed.forEach(function(f){addRef(f,false);});}},'-');
  var items=ui.phone?[it('photo','Photo Library',function(){pickFiles('image/*');},{disabled:none}),it('camera','Take Photo',function(){pickFiles('image/*','environment');},{disabled:none}),
    it('clip','Choose Files',function(){pickFiles();},{disabled:none}),'-',it('at','Reference a File or Folder…',function(){insertTrigger('@');})]
    :[it('at','Reference a File or Folder…',function(){insertTrigger('@');}),it('clip','Add Images or Files…',function(){pickFiles();},{disabled:none})];
  if(changed.length)items.push(it('plusminus','Files Changed This Session',null,{submenu:refs}));
  if(cmds){items.push('-');items.push(it('slashc',empty?'Commands…':'Commands… (clears the field first)',function(){ta.value='';insertTrigger('/');},{disabled:!empty}));}
  return items;
}
function insertTrigger(ch){var v=ta.value,at=ta.selectionStart==null?v.length:ta.selectionStart;var pre=v.slice(0,at),sp=pre&&!/\s$/.test(pre)?' ':'';ta.value=pre+sp+ch+v.slice(at);var p=(pre+sp+ch).length;focusComposer(true);ta.setSelectionRange(p,p);drafts[cur]=ta.value;autosize();syncSend();complete();}
function addRef(path,dir){var c=chipsOf(cur);if(c.some(function(x){return x.ref===path;}))return;c.push({ref:path,dir:dir,label:path});footEl._k=null;renderChips();syncSend();toast(fmt('Referenced {0}',dirName(path)||path));}
function renderChips(){
  chipsEl.textContent='';var c=cur?chipsOf(cur):[];compEl.classList.toggle('chips',c.length>0||(cur&&quotesOf(cur).length>0));
  c.forEach(function(x,i){
    var chip=el('span','dw-chip'+(x.img?' img':x.ref?' ref':''));
    if(x.img){var im=document.createElement('img');im.alt='';im.src=x.url;chip.appendChild(im);chip.title=x.label;}
    else{chip.appendChild(svg(x.dir?'folder':'doc',11));chip.appendChild(el('span',null,x.label));chip.title=x.path||x.ref||'';}
    if(x.busy)chip.style.opacity='.55';
    var rm=el('button','rm');rm.type='button';rm.appendChild(svg('xmark',8));setTip(rm,fmt('Remove {0}',x.label));rm.addEventListener('click',function(){c.splice(i,1);if(x.url)URL.revokeObjectURL(x.url);footEl._k=null;renderChips();syncSend();});chip.appendChild(rm);
    chipsEl.appendChild(chip);
  });
}
function pickFiles(accept,capture){var f=el('input');f.type='file';f.multiple=!capture;if(accept)f.accept=accept;if(capture)f.setAttribute('capture',capture);f.style.display='none';
  f.addEventListener('change',function(){if(f.files&&f.files.length)addFiles(f.files);f.remove();});document.body.appendChild(f);f.click();}
function pasteFiles(e){
  var cd=e.clipboardData,items=cd&&cd.items,files=[];if(!cd)return;
  if(items)for(var i=0;i<items.length;i++)if(items[i].kind==='file'){var f=items[i].getAsFile();if(f)files.push(f);}
  // A browser that lists the pasted image only among the files (no `file` item).
  if(!files.length&&cd.files&&cd.files.length)files=Array.prototype.slice.call(cd.files);
  if(files.length){e.preventDefault();addFiles(files);}
}
// Files dropped anywhere on the composer's box (the text, its padding, the chips, the bottom row) go
// to the composer, as in Deck (DeckComposerDropView); a target in the box's shape covers it meanwhile.
// Elsewhere in the column a file drag is refused, rather than left to the browser, which would open
// the file in place of the page. Text drags and the sidebar's tab drag (pointer events) are left alone.
var dropEl,dropDepth=0,dropT=0;
function dragHasFiles(e){return !!(e.dataTransfer&&Array.prototype.indexOf.call(e.dataTransfer.types||[],'Files')>=0);}
function showDrop(v){clearTimeout(dropT);if(!v)dropDepth=0;else dropT=setTimeout(function(){showDrop(false);},400);dropEl.classList.toggle('show',v);}
function installDrop(){
  dropEl=el('div','dw-drop');var b=el('div','b');b.appendChild(svg('clip',13));b.appendChild(el('span',null,T('Release to add as attachments')));dropEl.appendChild(b);compEl.appendChild(dropEl);
  compEl.addEventListener('dragenter',function(e){if(!dragHasFiles(e)||!cur)return;e.preventDefault();dropDepth++;showDrop(true);});
  // The browser repeats dragover while the pointer rests: the target goes 400 ms after the last.
  compEl.addEventListener('dragover',function(e){if(!dragHasFiles(e)||!cur)return;e.preventDefault();try{e.dataTransfer.dropEffect='copy';}catch(_e){P.log('deck:drop',_e);}showDrop(true);});
  compEl.addEventListener('dragleave',function(e){if(dragHasFiles(e)&&--dropDepth<=0)showDrop(false);});
  compEl.addEventListener('drop',function(e){if(!dragHasFiles(e))return;showDrop(false);var f=e.dataTransfer.files;if(f&&f.length&&cur){e.preventDefault();addFiles(f);focusComposer();}});
  mainEl.addEventListener('dragover',function(e){if(!dragHasFiles(e)||e.defaultPrevented)return;e.preventDefault();try{e.dataTransfer.dropEffect='none';}catch(_e){P.log('deck:drop',_e);}});
  mainEl.addEventListener('drop',function(e){if(dragHasFiles(e)&&!e.defaultPrevented)e.preventDefault();});
}
// Attachments go to the machine the agent runs on and reach it as `@path` (DeckAttachments): this
// server's, or a remote host's whose server takes them (the tree's host's `attachments`).
function filesHost(th,d){var h=d?d.host:th&&th.s.host;return h&&h!=='local'?h:null;}
function takesFiles(th,d){var id=filesHost(th,d);return !id||!!(hostOf(id)||{}).attachments;}
function addFiles(list){
  var th=threadOf(cur),d=pendingTab(cur),pane=cur;if(!pane)return;
  if(!takesFiles(th,d)){toast(fmt('Conversations on {0} take attachments once its Fugue Server is updated',(hostOf(filesHost(th,d))||{}).name||filesHost(th,d)),true);return;}
  Array.prototype.forEach.call(list,function(f){
    if(f.size>12*1024*1024){toast(fmt('{0} is larger than 12 MB',f.name),true);return;}
    var img=/^image\//.test(f.type),chip={img:img,label:f.name||T('Pasted image'),busy:true,url:img?URL.createObjectURL(f):null};chipsOf(pane).push(chip);renderChips();syncSend();
    var rd=new FileReader();rd.onload=function(){
      var url=String(rd.result),data=url.replace(/^data:[^,]*,/,'');
      // An image: the prompt's `@path` to the upload shows it in the conversation (imageStrip),
      // at once from what was pasted, later from the server (namedImage).
      P.api('POST',{action:'deckUpload',pane:th?pane:undefined,host:th?undefined:filesHost(th,d)||undefined,name:f.name||'pasted.png',data:data}).then(function(j){chip.path=j.path;chip.busy=false;if(img)C.rememberUpload(j.path,url);if(pane===cur){renderChips();syncSend();}})
        .catch(function(e){var c=chipsOf(pane),i=c.indexOf(chip);if(i>=0)c.splice(i,1);if(pane===cur){renderChips();syncSend();}failToast(e);});
    };rd.readAsDataURL(f);
  });
}
function renderQuotes(){
  quotesEl.textContent='';(cur?quotesOf(cur):[]).forEach(function(q,i){
    var card=el('div','dw-quote'),b=el('div','qb');b.appendChild(el('div','qh',q.head));b.appendChild(el('div','qt',q.text));card.appendChild(b);
    var x=el('button');x.type='button';x.appendChild(svg('xmark',9));setTip(x,'Remove quote');x.addEventListener('click',function(){quotesOf(cur).splice(i,1);footEl._k=null;renderQuotes();renderChips();});card.appendChild(x);
    quotesEl.appendChild(card);
  });
}
// 引用 under a reply (the conversation's onQuote): the selected part of it, else all of it
// (DeckConversationView.quote).
function quoteReply(text){
  var sel=window.getSelection(),part=sel&&String(sel).trim(),flat=function(v){return String(v).replace(/[*_`#>|\s-]+/g,' ').trim();};
  addQuote(part&&flat(text).indexOf(flat(part))>=0?part:text,false);
}
function addQuote(text,mine){
  if(!cur)return;var th=threadOf(cur),who=agentName(S(cur).t,th);text=text.slice(0,4000);
  quotesOf(cur).push({text:text,mine:mine,head:mine?T('Quoting my earlier message'):fmt('Quoting {0}’s message',who),who:who});
  footEl._k=null;renderQuotes();renderChips();syncSend();focusComposer(true);
}
// The prompt as sent: references, quotes, then the text (DeckModels.composedPrompt).
function composed(text){
  var c=chipsOf(cur).filter(function(x){return x.path||x.ref;}).map(function(x){var p=x.path||x.ref;return /\s/.test(p)?'@"'+p+'"':'@'+p;});
  // Each quote headed as deckQuoteHeading heads it: English, whatever the page's language.
  var q=quotesOf(cur).map(function(x){var head=x.mine?'> Quoting my earlier message:':'> Quoting '+x.who+'\'s reply:';return head+'\n'+x.text.split('\n').map(function(l){return '> '+l;}).join('\n');});
  var parts=[];if(c.length)parts.push(c.join(' '));if(q.length)parts.push(q.join('\n\n'));if(text)parts.push(text);
  return parts.join(c.length&&!q.length?'\n':'\n\n');
}

// ── @ and / completion (DeckMentionIndex, DeckComposerCommands) ──
var SLASH={claude:['compact','clear','init','add-dir','btw'],codex:['compact','review','init','new','btw'],traex:['compact','init','btw'],cursor:['summarize','clear','plan','ask','debug','goal','commit','add-dir','btw'],
  'cursor-agent':['summarize','clear','plan','ask','debug','goal','commit','add-dir','btw'],grok:['compact','new','plan'],agy:['compact','clear','btw']};
function slashFor(agent){return (SLASH[agent]||[]).map(function(n){return {name:n,source:'builtin'};});}
var completeT=0;
function completeSoon(){clearTimeout(completeT);completeT=setTimeout(complete,60);}
function token(){
  var v=ta.value,at=ta.selectionStart;if(at==null||at!==ta.selectionEnd)return null;
  var pre=v.slice(0,at),m=/(^|\s)([@/])([^\s@]*)$/.exec(pre);if(!m)return null;
  if(m[2]==='/'&&pre.trim()!==m[2]+m[3])return null;
  return {kind:m[2],q:m[3],start:at-m[3].length-1,end:at};
}
function complete(){
  var tk=token();if(!tk){closePop();return;}
  var pane=cur,th=threadOf(cur),d=pendingTab(cur);
  if(tk.kind==='/'){
    var list=(info().commands&&info().commands.length?info().commands:slashFor(d?d.agent:curAgentId(th,null))).filter(function(c){return c.name.toLowerCase().indexOf(tk.q.toLowerCase())===0||(tk.q&&c.name.toLowerCase().indexOf(tk.q.toLowerCase())>=0);});
    showPop(tk,list.map(function(c){return {slash:c};}));return;
  }
  if(d||!th){closePop();return;}
  var seq=(comp.mseq=(comp.mseq||0)+1);
  P.api('POST',{action:'deckMentions',pane:pane,query:tk.q}).then(function(j){if(seq!==comp.mseq||pane!==cur)return;var t2=token();if(!t2||t2.kind!=='@')return;showPop(t2,(j.items||[]).map(function(x){return {file:x};}));}).catch(function(e){P.log('deck:mentions',e);});
}
var SRC={builtin:'Built-in',user:'Personal',project:'Project',plugin:'Plugin'};
function showPop(tk,rows){
  if(!rows.length){closePop();return;}
  if(!popEl){popEl=el('div','dw-pop');compEl.appendChild(popEl);popEl.addEventListener('mousedown',function(e){e.preventDefault();});}
  comp.pop={tk:tk,rows:rows,sel:Math.min(comp.pop&&comp.pop.tk.kind===tk.kind?comp.pop.sel:0,rows.length-1)};
  drawPop();
}
function drawPop(){
  var p=comp.pop;popEl.textContent='';
  p.rows.forEach(function(r,i){
    var row=el('div','dw-prow2'+(i===p.sel?' sel':''));
    if(r.slash){row.appendChild(el('span','tr','/'+r.slash.name));if(r.slash.hint)row.appendChild(el('span','hn',r.slash.hint));row.appendChild(el('span','ds',r.slash.description||''));
      row.appendChild(el('span','src',r.slash.plugin?T('Plugin')+' '+r.slash.plugin:T(SRC[r.slash.source]||'Built-in')));}
    else{var f=r.file;row.appendChild(svg(f.dir?'folder':'doc',11));row.appendChild(el('span','nm',dirName(f.path)+(f.dir?'/':'')));row.appendChild(el('span','dr',f.path.indexOf('/')>=0?f.path.slice(0,f.path.lastIndexOf('/')):''));
      if(f.changed)row.appendChild(el('span','chg',T('changed')));}
    if(i===p.sel){var kc=el('span','dw-kc kc','Tab');row.appendChild(kc);}
    row.addEventListener('mousemove',function(){if(p.sel!==i){p.sel=i;drawPop();}});
    row.addEventListener('click',function(){acceptPop(i);});
    popEl.appendChild(row);
  });
  var s=popEl.children[p.sel];if(s&&s.scrollIntoView)s.scrollIntoView({block:'nearest'});
}
function closePop(){if(popEl){popEl.remove();popEl=null;}comp.pop=null;}
function acceptPop(i){
  var p=comp.pop;if(!p)return;var r=p.rows[i==null?p.sel:i],v=ta.value;if(!r)return;
  if(r.slash){var ins='/'+r.slash.name+(r.slash.args?' ':' ');ta.value=v.slice(0,p.tk.start)+ins+v.slice(p.tk.end);var at=p.tk.start+ins.length;ta.setSelectionRange(at,at);}
  else{ta.value=v.slice(0,p.tk.start)+v.slice(p.tk.end).replace(/^ /,'');ta.setSelectionRange(p.tk.start,p.tk.start);addRef(r.file.path,!!r.file.dir);}
  drafts[cur]=ta.value;closePop();autosize();syncSend();focusComposer(true);
}

// ── The composer's keys (DeckPromptEditor) ──
function composerKey(e){
  if(e.isComposing||e.keyCode===229)return;
  var k=e.key,plain=!e.shiftKey&&!e.altKey&&!e.ctrlKey;
  if(comp.pop){
    if(k==='ArrowDown'||k==='ArrowUp'){e.preventDefault();var n=comp.pop.rows.length;comp.pop.sel=(comp.pop.sel+(k==='ArrowDown'?1:-1)+n)%n;drawPop();return;}
    if((k==='Enter'&&plain)||k==='Tab'){e.preventDefault();acceptPop();return;}
    if(k==='Escape'){e.preventDefault();if(comp.pop.tk.kind==='/'){ta.value='';drafts[cur]='';autosize();syncSend();}else{ta.setRangeText(' ',ta.selectionStart,ta.selectionEnd,'end');}closePop();return;}
  }
  if(k==='Enter'&&plain){if(ui.phone)return;e.preventDefault();send();return;}
  if(k==='Escape'){
    if(comp.picker){e.preventDefault();closePicker();return;}
    if(cur&&comp.handoff[cur]){e.preventDefault();cancelHandoff();return;}
    if(cur&&threadOf(cur)&&inputActivity(cur)==='working'){e.preventDefault();stop();}
    return;
  }
  // Prompt history (40 per thread): ↑ on the first line, ↓ on the last.
  if((k==='ArrowUp'||k==='ArrowDown')&&plain&&!e.metaKey&&cur){
    var v=ta.value,at=ta.selectionStart,h=comp.hist[cur]||[];if(!h.length)return;
    if(k==='ArrowUp'&&v.slice(0,at).indexOf('\n')>=0)return;if(k==='ArrowDown'&&v.slice(at).indexOf('\n')>=0)return;
    if(comp.histAt==null){if(k==='ArrowDown')return;comp.stash=v;comp.histAt=h.length;}
    var i=comp.histAt+(k==='ArrowUp'?-1:1);if(i<0)return;e.preventDefault();
    comp.histAt=i;ta.value=i>=h.length?(comp.stash||''):h[i];if(i>=h.length)comp.histAt=null;var end=ta.value.length;ta.setSelectionRange(end,end);drafts[cur]=ta.value;autosize();syncSend();
  }
}

// ── Sending (DeckStore.sendPrompt, sendRawInput, interruptAgent) ──
function send(){
  var raw=ta.value.trim(),pane=cur,d=pendingTab(pane);if(!pane)return;
  if(chipsOf(pane).some(function(x){return x.busy;})){toast(T('Attachments are still uploading'),true);return;}
  var text=composed(raw);if(!text||d&&d.launching)return;
  if(d){ta.value='';drafts[pane]='';comp.chips[pane]=[];comp.quotes[pane]=[];autosize();footEl._k=null;launchDraft(d,text);return;}
  var th=threadOf(pane);if(!th)return;
  var ho=comp.handoff[pane],g=screenOf(pane).gate;
  // An interstitial up takes no prompt: the message stays in the composer (DeckStore.sendPrompt).
  if(g&&!ho){var who=agentName(S(pane).t,th);toast(fmt2('{0} is waiting for you to handle “{1}”; choose above first. The message is still in the composer',who,gateSubject(g,who),''),true);return;}
  var h=comp.hist[pane]=comp.hist[pane]||[];if(raw&&h[h.length-1]!==raw){h.push(raw);if(h.length>40)h.shift();}comp.histAt=null;
  ta.value='';drafts[pane]='';comp.chips[pane]=[];comp.quotes[pane]=[];autosize();closePop();footEl._k=null;
  if(ho){sendHandoff(th,ho,text,raw);return;}
  // A /btw goes at once, never held or queued, into the terminal also of a CLI on the server's
  // app-server; its answer shows in a card.
  if(/^(claude|codex|traex|cursor-agent|cursor|agy)$/.test(curAgentId(th,null))&&/^\/btw\s+\S/.test(text)){askSide(pane,th,text);return;}
  deliver(pane,th,text,raw);
}
// The agents whose own input box Deck reads and empties before a prompt (readsTerminalInput).
function readsInput(th){return !th.s.host&&/^(claude|codex|traex|cursor-agent|cursor|agy)$/.test(curAgentId(th,null));}
// Whether the server can be reached, before a prompt is sent: known when it answered in the last
// 5 s, else asked. A prompt held back here was not sent, for certain.
var reaching=null;
function reach(){
  if(Date.now()-(P.api.at||0)<5000)return Promise.resolve();
  if(reaching)return reaching;
  P.hurry();
  function no(){reaching=null;throw new Error('link');}
  return reaching=_wbFetch(location.pathname,{method:'HEAD',cache:'no-store',credentials:'same-origin'},8000).then(function(r){if(r.status>=500)no();reaching=null;},no);
}
// The prompt typed into the agent's terminal; queued while it works. `raw` goes back to the
// composer if it could not be sent.
function deliver(pane,th,text,raw){
  var a=inputActivity(pane),app=!!screenOf(pane).app_server,sw=comp.pendingSwitch[pane];
  var t=S(pane).t,p={text:text,queued:a==='working'&&!app&&!sw,at:Date.now(),from:t&&t.turns.length?t.turns[0].id:null,before:asSent(text,t)};
  (pend[pane]=pend[pane]||[]).push(p);syncSend();
  renderConv(true);
  S(pane).sendErr='';
  // Read on from what is held: the whole conversation again took a phone seconds to see its prompt.
  function sent(){p.sent=true;setTimeout(fetchNow,350);}
  // Not sent (DeckStore drops the prompt and says so): the text goes back to the composer.
  function fail(e,say){
    // No answer came, or the connection broke (a TypeError of fetch): it may have gone all the same.
    // In the conversation by now, it did; else the words under the composer say so, and the reader
    // decides whether to send it again.
    var lost=!!e&&(e.message==='timeout'||e.name==='TypeError');if(lost&&asSent(text,S(pane).t,p.from)>p.before){sent();return;}
    var list=pend[pane]||[],i=list.indexOf(p);if(i>=0)list.splice(i,1);
    S(pane).sendErr=lost?T('The server did not answer, so this message may or may not have been sent. Check the conversation before sending it again'):T('Not sent')+': '+G._wbWhy(e,{input:T('the terminal’s input box holds unsent text')});
    if(!drafts[pane])drafts[pane]=raw;
    if(pane===cur){if(!ta.value){ta.value=raw;autosize();}lastConvKey='';renderConv();}
    if(say)toast(say,true);
  }
  function go(){reach().then(post,function(e){fail(e);});}
  function post(){
    // The server's app-server thread: app_server.prompt (a turn, or Steer into the running one).
    // With the speed picked (Codex's service tier) until the thread reports it.
    if(app){P.api('POST',{action:'deckAppServer',pane:pane,op:'prompt',text:text,mode:'auto',plan:!!comp.plan[pane],speed:speedToSend(pane)}).then(sent).catch(function(e){fail(e);});return;}
    // The server sends it as Deck does (agent_input): a Codex/TRAE on its own gets it through
    // its queue (`codex queue`), else the terminal's own input box is emptied first (`clear`,
    // clearTerminalInputBeforeSending) and the text typed, Enter once it shows on screen.
    P.api('POST',{action:'deckSend',pane:pane,text:text,clear:readsInput(th)}).then(function(j){p.via=j&&j.via;sent();toldLeft(j);})
      .catch(function(e){fail(e,refusedFor(e,'input')?T('The terminal’s input box holds unsent text, and Fugue Agents couldn’t clear it, so nothing was sent to keep the two apart'):null);});
  }
  // A model switch waits for the agent to rest, and the prompt waits for the switch (switchFirst).
  if(sw){p.held=true;(sw.held=sw.held||[]).push({go:function(){p.held=false;go();},fail:function(){fail({key:'switch'},fmt('{0} couldn’t switch the model first; the message wasn’t sent and is back in the composer',agentName(S(pane).t,th)));},at:Date.now()});applySwitches();return;}
  go();
}
// 继续目标 on a paused goal (DeckStore.resumePausedGoal). Codex and TRAE resume it with their own
// /goal resume, which marks it active again so the agent goes on by itself; a prompt only ran a
// turn and left it paused (user report 2026-12-19). It is typed into the agent's terminal as a
// command, also for a CLI on the server's app-server, whose terminal UI is in the tab: no bubble,
// never queued, no app_server.prompt (a turn would hand the text to the model). Every other agent
// gets Deck's words for it as a prompt (DeckStore.goalResumePrompt): English, whatever the page's
// language (user decision 2026-12-19; it was 继续完成目标).
var GOAL_RESUME_PROMPT='Continue working toward the goal';
function resumeGoal(pane){
  var th=threadOf(pane);if(!th)return;
  if(/^(codex|traex)$/.test(curAgentId(th,null)))typeCommand(pane,th,'/goal resume');
  else deliver(pane,th,GOAL_RESUME_PROMPT,'');
}
// The server still found the text in Claude Code's input box after its Enter (`left`, agent_input):
// told of, never sent again by the page (DeckStore.serverSubmit).
function toldLeft(j){if(j&&j.left)toast(T('This message may not have been sent: it is still in the terminal’s input box. Check it in the terminal'),true,8000);}
// A command typed into the agent's terminal as the composer types a /command
// (DeckStore.sendTerminalCommand): not into a screen only the user answers; after a model switch
// waiting for the tab; the input box emptied first, nothing typed when it can't be; at once while
// the agent works or asks. Nothing goes back into the composer.
function typeCommand(pane,th,cmd){
  var g=screenOf(pane).gate;
  if(g){var who=agentName(S(pane).t,th);toast(fmt2('{0} is waiting for you to handle “{1}”; choose above first. {2} was not typed',who,gateSubject(g,who),cmd),true);return;}
  function go(){
    (readsInput(th)?P.api('POST',{action:'deckClear',pane:pane}):Promise.resolve()).then(function(){return P.api('POST',{action:'deckSend',pane:pane,text:cmd});})
      .then(function(j){toldLeft(j);S(pane).hash='';setTimeout(fetchNow,350);})
      .catch(function(e){if(refusedFor(e,'input'))toast(fmt('The terminal’s input box holds unsent text, and Fugue Agents couldn’t clear it, so {0} was not typed to keep the two apart',cmd),true);else failToast(e);});
  }
  var sw=comp.pendingSwitch[pane];
  if(sw){(sw.held=sw.held||[]).push({go:go,fail:function(){toast(fmt2('{0} couldn’t switch the model first; {1} was not typed',agentName(S(pane).t,th),cmd,''),true);},at:Date.now()});applySwitches();return;}
  go();
}
// A handoff: the other agent starts in this tab with the summary, the old one closes
// (DeckStore.switchAgentInPlace through nav deckLaunch with `replace`).
function sendHandoff(th,ho,text,raw){
  var pane=th.p.id;delete comp.handoff[pane];
  var body={action:'deckLaunch',replace:pane,agent:ho.agent,cwd:th.p.path||undefined,prompt:handoffPrompt(th,text,ho.carry),model:ho.model||undefined,effort:ho.effort||undefined,speed:ho.agent==='codex'&&ho.speed&&ho.speed!=='default'?ho.speed:undefined};
  toast(fmt('Switching this tab to {0}',agentTitle(ho.agent,th.s.host)));
  C.wholeTurns(pane,S(pane)).then(function(turns){return P.api('POST',body).then(function(j){if(j&&j.pane)C.carry(pane,j.pane,turns,agentName(S(pane).t,th),agentTitle(ho.agent,th.s.host));return j;});}).then(function(j){return P.refresh().then(function(){if(j&&j.pane){cur=null;select(j.pane);if(!threadOf(j.pane)){var d={id:'deck-new-'+(++ui.pendSeq),session:th.s.id,host:th.s.host||null,cwd:th.p.path,agent:ho.agent,title:T('New Agent'),launching:true,waitFor:j.pane};ui.pending.push(d);cur=null;select(d.id);}}toast(fmt('Switched this tab to {0}',agentTitle(ho.agent,th.s.host)));});})
    .catch(function(e){comp.handoff[pane]=ho;if(pane===cur&&!ta.value){ta.value=raw;autosize();}footEl._k=null;renderFootOnly();failToast(e);});
}
function keys(seq){if(cur)P.api('POST',{action:'deckSend',pane:cur,text:seq,raw:true}).then(function(){setTimeout(fetchNow,350);}).catch(failToast);}
var stopping=new Set();
function stop(){
  var pane=cur;
  if(!pane||stopping.has(pane))return;
  var screen=screenOf(pane),agent=screen.agent||curAgentId(threadOf(pane),null);
  // Ctrl+C clears a Codex draft without stopping the turn. Esc preserves it.
  // Never send a second key after an ambiguous hosted request failure.
  var escape=agent==='codex'||agent==='traex'||agent==='trae';
  var request=screen.app_server?{action:'deckAppServer',pane:pane,op:'interrupt'}:
    {action:'deckSend',pane:pane,text:escape?'\u001b':'\u0003',raw:true};
  stopping.add(pane);
  P.api('POST',request).then(function(){
    if(cur===pane)toast(T(screen.app_server||escape?'Requested to interrupt the current turn':'Interrupt sent (Ctrl+C)'));
    setTimeout(function(){stopping.delete(pane);if(cur===pane)fetchNow();},350);
  }).catch(function(e){stopping.delete(pane);if(cur===pane)failToast(e);});
}
// A prompt the page handed to Codex's / TRAE's own queue (deckSend `via: queue`) that still waits
// after the turn ended by an interrupt (the conversation's last turn is the "已中断" notice):
// they start their queue themselves only after a turn that ends normally. The server sends it
// once the agent rests (fugue_conversations::queue_after_interrupt); until then, or where it could not
// (text in the agent's input box), the bubble says so and keeps Send Now.
function leftByInterrupt(p,t,a){
  if(!p||!p.queued||p.via!=='queue'||a==='working'||!t||!t.turns||!t.turns.length)return false;
  var last=t.turns[t.turns.length-1];return last.kind==='notice'&&last.text==='已中断';
}
// A queued prompt, as far as its agent can (fugue_conversations::agent_queue): Edit takes it back (a prompt
// the page still holds, or the whole queue of Claude Code or Antigravity), Send Now sends the queue
// at once; for Codex / TRAE only the prompt an interrupt left in theirs (`left`, leftByInterrupt).
function queuedActions(text,p,left){
  var box=el('span','dw-qact'),th=threadOf(cur),id=curAgentId(th,null),pane=cur;
  // Pressed while the server still types the prompt into the terminal: done once that is over.
  function onceSent(b,go){
    if(!p||p.sent){go();return;}
    b.disabled=true;
    var timer=setInterval(function(){if(!p.sent&&(pend[pane]||[]).indexOf(p)>=0)return;clearInterval(timer);b.disabled=false;if(p.sent)go();},150);
  }
  var ed=el('button',null,T('Edit'));ed.type='button';
  ed.addEventListener('click',function(){onceSent(ed,function(){
    ed.disabled=true;P.api('POST',{action:'deckQueue',pane:pane,op:'edit'}).then(function(j){if(j&&j.text!=null){var own=cur===pane?ta.value:drafts[pane]||'',back=j.text+(own.trim()?'\n\n'+own:'');drafts[pane]=back;if(cur===pane){ta.value=back;autosize();}syncSend();pend[pane]=[];lastConvKey='';S(pane).hash='';fetchNow();focusComposer(true);}})
      .catch(function(e){ed.disabled=false;toast(e&&e.message==='queue'?G._wbWhy(e):T('The terminal’s queue could not be taken back; edit it in the terminal'),true);P.log('deck:edit',e);});
  });});
  if(id==='claude'||id==='agy')box.appendChild(ed);
  if(/^(claude|agy|cursor-agent|cursor)$/.test(id)||left){var sn=el('button',null,T('Send Now'));sn.type='button';
    sn.addEventListener('click',function(){onceSent(sn,function(){sn.disabled=true;P.api('POST',{action:'deckQueue',pane:pane,op:'sendNow',text:text}).then(function(){if(left&&p)p.queued=false;toast(T('Sent now'));S(pane).hash='';lastConvKey='';setTimeout(fetchNow,400);setTimeout(function(){sn.disabled=false;},2000);})
      .catch(function(e){sn.disabled=false;var why=e&&e.message;
        toast(why==='input'?T('The terminal’s input box holds unsent text; Enter would send it too, so nothing was sent'):why==='unsent'?fmt('{0} did not take the message; it is still waiting',agentName(S(pane).t,th)):
          why==='first'?T('Another message goes before this one; send that one first'):why==='busy'?fmt('{0} is working again and takes the message after this turn',agentName(S(pane).t,th)):T('The agent is not holding a queue to send now'),true);P.log('deck:sendNow',e);});});});box.appendChild(sn);}
  return box;
}

// ── The cards that ask ──
// An approval in the terminal (the approval banner): its choices as buttons.
function approvalCard(ap){
  var card=el('div','dw-gate amber'),h=el('div','gh');h.appendChild(svg('shield',12));h.appendChild(el('span',null,T('Waiting for approval')));card.appendChild(h);
  card.appendChild(el('div','gm',ap.message||T('The agent is waiting for your confirmation')));
  var row=el('div','gb'+(ap.choices.length>3?' col':''));
  ap.choices.forEach(function(c){var b=el('button','dw-gbtn'+(c.is_primary?'':c.is_danger?' danger':' sec'),c.label);b.type='button';b.addEventListener('click',function(){keys(c.sequence);});row.appendChild(b);});
  card.appendChild(row);return card;
}
// A question the agent asks in the terminal (DeckClaudeQuestionCard): options, own text, submit;
// the answer is typed into its picker (nav deckAnswer).
var qstate={};
function questionCard(pq,agent){
  // Codex's async question (request_user_input_async, picker_kind codex_async/traex_async): it
  // waits for an answer while the agent works on; the answer goes back as a message, not keys.
  var async=/_async$/.test(pq.picker_kind||'');
  var id=pq.tool_use_id,st=qstate[cur];if(!st||st.id!==id)st=qstate[cur]={id:id,ans:pq.questions.map(function(){return {sel:[],text:''};})};
  var card=el('div','dw-gate'),h=el('div','gh');h.appendChild(svg('qbubble',11));h.appendChild(el('span',null,fmt(async?'{0} is waiting for your answer':'{0} is asking in the terminal',agent)));card.appendChild(h);
  var list=el('div','gq'),pane=cur,stepped=pq.total_questions>1&&pq.current_question!=null;
  pq.questions.forEach(function(q,qi){
    var a=st.ans[qi],box=el('div');
    // The header's capsule and the question on one line (DeckClaudeQuestionCard).
    var qr=el('div','qr');if(q.header)qr.appendChild(el('span','qhd',q.header));
    var qq=el('div','qq',q.question);if(q.multi_select)qq.appendChild(el('span','qm',T('Choose any')));qr.appendChild(qq);box.appendChild(qr);
    var opts=el('div','qo');
    (q.options||[]).forEach(function(o,oi){
      var onNow=a.sel.indexOf(oi)>=0,b=el('button','dw-opt'+(onNow?' on':''));b.type='button';
      b.appendChild(svg(q.multi_select?(onNow?'sqcheck':'sq'):(onNow?'radio':'circ'),12));
      var tx=el('span');tx.appendChild(el('b',null,o.label));if(o.description)tx.appendChild(el('small',null,o.description));b.appendChild(tx);
      b.addEventListener('click',function(){if(q.multi_select){var i=a.sel.indexOf(oi);if(i>=0)a.sel.splice(i,1);else a.sel.push(oi);}else{a.sel=[oi];a.text='';}footEl._k=null;renderFootOnly();});
      opts.appendChild(b);
    });
    box.appendChild(opts);
    var ow=el('input','ow');ow.placeholder=T(q.multi_select?'Write another (it is chosen too)…':'Or type your own answer…');ow.value=a.text;
    ow.addEventListener('input',function(){a.text=ow.value;if(!q.multi_select&&a.text)a.sel=[];submit.disabled=!ready();syncOpts();});
    ow.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Enter'&&!e.isComposing&&ready()){e.preventDefault();answer();}});
    function syncOpts(){Array.prototype.forEach.call(opts.children,function(b,oi){var on2=a.sel.indexOf(oi)>=0;b.classList.toggle('on',on2);b.firstChild.replaceWith(svg(q.multi_select?(on2?'sqcheck':'sq'):(on2?'radio':'circ'),12));});}
    box.appendChild(ow);list.appendChild(box);
  });
  card.appendChild(list);
  var f=el('div','gf');f.appendChild(el('span','nt',fmt(async?'Your answer is sent to {0} as a message':'Answers are typed into {0}’s picker in the terminal',agent)));
  if(pq.picker_kind&&!async){var sk=el('button','dw-gbtn sec',T('Skip'));sk.type='button';sk.addEventListener('click',function(){st.sent=id;footEl._k=null;renderFootOnly();
    P.api('POST',{action:'deckAnswer',pane:pane,tool_use_id:id,skip:true,answers:[]}).then(function(){S(pane).hash='';setTimeout(fetchNow,400);}).catch(function(){st.sent=null;keys('\u001b');});});f.appendChild(sk);}
  var last=!stepped||pq.current_question>=pq.total_questions-1;
  var submit=el('button','dw-gbtn',T(last?'Submit Answers':'Next Question'));submit.type='button';f.appendChild(submit);card.appendChild(f);
  function ready(){return st.ans.every(function(a){return a.sel.length||a.text.trim();});}
  submit.disabled=!ready();
  function answer(){
    if(!ready()){toast(T('Choose an option or write an answer for every question'),true);return;}
    st.sent=id;footEl._k=null;renderFootOnly();
    P.api('POST',{action:'deckAnswer',pane:pane,tool_use_id:id,answers:st.ans.map(function(a){return {selected:a.sel,text:a.text.trim()||undefined};})})
      .then(function(){S(pane).hash='';setTimeout(fetchNow,400);})
      .catch(function(e){st.sent=null;if(pane===cur){footEl._k=null;renderFootOnly();}
        var k=e&&e.message;toast(T(k==='answered'?'This question was already answered in the terminal':k==='remote'?'This terminal can’t be driven remotely; answer in the terminal':'The terminal is not on this question (it may have been answered there); answer in the terminal'),true);});
  }
  submit.addEventListener('click',answer);
  return card;
}

// ── The cards from the agent's screen and the server (DeckComposerView's stack): the to-do list
// or the app-server's plan, an interstitial, the app-server's approvals and questions, /btw, the
// quotes waiting in another thread. What the screen shows comes from nav deckScreen. ──
var UI_CSS4=[
// To-do card (DeckTodoCard) and the plan checklist: card fill, radius 12.
'.dw-todo-card,.dw-plan{padding:5px 12px;border:1px solid var(--d-border);border-radius:12px;background:var(--d-card)}',
'.dw-todo-card .th,.dw-plan .th{display:flex;align-items:center;gap:7px;height:22px;width:100%;padding:0;border:0;background:none;color:var(--d-fg);font:600 12px/1 var(--d-font);text-align:left}',
'.dw-todo-card .th>svg:first-child{color:var(--d-accent)}.dw-todo-card.done .th>svg:first-child{color:var(--d-green)}',
'.dw-todo-card .cnt,.dw-plan .cnt{font:500 10.5px/1 var(--d-mono);color:var(--d-fg2)}.dw-plan .cnt{padding:2px 6px;border-radius:7px;background:var(--d-pill)}',
'.dw-todo-card .bar{position:relative;flex:0 0 48px;height:3px;border-radius:1.5px;background:rgba(var(--d-fg-rgb),.08)}html[data-appearance="dark"] .dw-todo-card .bar{background:rgba(var(--d-fg-rgb),.14)}',
'.dw-todo-card .bar i{position:absolute;left:0;top:0;bottom:0;border-radius:1.5px;background:var(--d-accent)}.dw-todo-card.done .bar i{background:var(--d-green)}',
'.dw-todo-card .hl,.dw-plan .hl{flex:1;min-width:0;display:flex;align-items:center;gap:5px;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;color:var(--d-fg2);font:400 12px/1 var(--d-font)}.dw-todo-card .hl svg{color:var(--d-accent)}',
'.dw-todo-card .hist{margin-left:auto;padding:0;border:0;background:none;color:var(--d-accent);font:500 11px/1 var(--d-font)}.dw-todo-card .chev,.dw-plan .chev{margin-left:auto;color:var(--d-fg3)}.dw-todo-card .hist+.chev{margin-left:6px}',
'.dw-todo-card .items,.dw-plan .items{display:flex;flex-direction:column;gap:5px;margin:4px 0 3px;max-height:190px;overflow-y:auto}',
'.dw-todo-card .it,.dw-plan .it{display:flex;flex:0 0 auto;align-items:center;gap:6px;min-height:15px;font:400 12px/1.25 var(--d-font);color:var(--d-fg2)}',
'.dw-todo-card .it.completed,.dw-plan .it.completed{color:var(--d-fg3);text-decoration:line-through}.dw-todo-card .it.completed svg,.dw-plan .it.completed svg{color:var(--d-green);opacity:.75}',
'.dw-todo-card .it.in_progress,.dw-plan .it.in_progress{color:var(--d-fg);font-weight:500}.dw-todo-card .it.in_progress svg{color:var(--d-accent)}.dw-todo-card .it.pending svg,.dw-plan .it.pending svg{color:var(--d-fg3);opacity:.8}',
'.dw-todo-card .ex{margin:4px 0 0 21px;color:var(--d-fg3);font-size:11px;line-height:1.35;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}',
'.dw-spin.mini{width:9px;height:9px;border-width:1.5px}',
'.dw-gate .qr{display:flex;align-items:center;flex-wrap:wrap;gap:4px 8px}.dw-gate .qr .qhd{margin-bottom:0}',
// The to-do history popover.
'.dw-hpop{position:fixed;z-index:40;width:340px;max-height:320px;display:flex;flex-direction:column;border-radius:10px;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 10px 30px rgba(0,0,0,.18);font-size:12px}',
'.dw-hpop b{padding:10px 12px 6px;font:600 12px/1.2 var(--d-font)}.dw-hpop .hl{overflow-y:auto;max-height:260px;padding:0 6px 8px}.dw-hpop .hr{display:flex;align-items:center;gap:6px;padding:3px 6px;color:var(--d-fg2)}',
'.dw-hpop .hr time{font:11px var(--d-mono);color:var(--d-fg3)}.dw-hpop .hr .sm{color:var(--d-fg3)}.dw-hpop .hr .tx{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dw-hpop .e{padding:12px;color:var(--d-fg3)}',
// The gate card's code box, footnote, and the dashed /btw card.
'.dw-gate .gc{margin-top:8px;padding:8px 10px;border-radius:8px;background:var(--d-code);font:12px/1.45 var(--d-mono);white-space:pre-wrap;word-break:break-word;user-select:text;color:var(--d-fg)}',
'.dw-gate .gr{margin-top:6px;color:var(--d-fg2);font-size:11.5px;line-height:1.4}.dw-gate .gn{margin-top:8px;color:var(--d-fg3);font-size:10.5px;line-height:1.4}',
'.dw-gate .ghd{margin-top:6px;font:600 13px/1.3 var(--d-font);color:var(--d-fg)}.dw-gate .gd{margin-top:6px;font-size:11px;color:var(--d-fg3)}.dw-gate .gd code{font:11px var(--d-mono);color:var(--d-fg2)}',
'.dw-gate .gm a{color:var(--d-accent)}.dw-gbtn.decl{background:var(--d-pill);box-shadow:inset 0 0 0 1px var(--d-border);color:var(--d-red);font-weight:500}',
'.dw-gbtn.deny{background:color-mix(in srgb,var(--d-red) 10%,transparent);box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--d-red) 30%,transparent);color:var(--d-red);font-weight:500}',
'.dw-side-card{position:relative;padding:10px 12px 10px 18px;border-radius:12px;background:color-mix(in srgb,var(--d-card) 70%,transparent);border:1px dashed var(--d-border2)}',
'html[data-appearance="dark"] .dw-side-card{background:color-mix(in srgb,var(--d-card) 55%,transparent)}',
'.dw-side-card::before{content:"";position:absolute;left:8px;top:10px;bottom:10px;width:3px;border-radius:1.5px;background:rgba(var(--d-fg-rgb),.3)}',
'.dw-side-card .sh{display:flex;align-items:center;gap:6px;color:var(--d-fg3);font:500 11px/1.3 var(--d-font)}.dw-side-card .sh b{color:var(--d-fg2);font-weight:600}',
'.dw-side-card .sh .x{margin-left:auto;width:18px;height:18px;padding:0;border:0;background:none;color:var(--d-fg3)}',
'.dw-side-card .sq>span{display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:6;overflow:hidden}.dw-side-card .sq{width:fit-content;max-width:calc(100% - 56px);margin:7px 0 0 auto;padding:7px 12px;border:1px solid var(--d-border);border-radius:13px;background:var(--d-bubble);font:12.8px/1.45 var(--d-font);color:var(--d-fg);overflow-wrap:anywhere;white-space:pre-wrap;user-select:text}.dw-side-card .sa{margin-top:6px;max-height:220px;overflow-y:auto;font:12.8px/1.45 var(--d-font);white-space:pre-wrap;user-select:text;color:var(--d-fg)}.dw-side-card .sa.md{white-space:normal}',
'.dw-side-card .ss{display:flex;align-items:center;gap:6px;margin-top:6px;color:var(--d-fg3);font-size:11.5px}',
// A side chat: all of it in one scroller, and the field to ask on in it.
'.dw-side-card .sc{max-height:300px;overflow-y:auto;overscroll-behavior:contain}.dw-side-card .sc .sa{max-height:none;overflow:visible}.dw-side-card .se+.se{margin-top:12px}',
'.dw-side-card .sk{display:flex;align-items:flex-end;gap:6px;margin-top:10px}.dw-side-card .sk textarea{box-sizing:border-box;flex:1;min-width:0;height:33px;max-height:87px;padding:7.5px 11px;border:1px solid var(--d-border2);border-radius:8px;outline:0;background:var(--d-card);color:var(--d-fg);font:12.5px/18px var(--d-font);resize:none;overflow-y:auto;box-shadow:none}',
'.dw-side-card .sk textarea:focus{border-color:var(--d-accent);box-shadow:inset 0 0 0 .5px var(--d-accent)}.dw-side-card .sk .dw-send{flex:0 0 26px;width:26px;height:26px;margin:0 0 3.5px}.dw-side-card .sk .dw-send svg{width:11px;height:11px}',
// The quotes waiting in another thread, at the top of the composer card.
'.dw-qelse{display:flex;align-items:center;gap:6px;padding:9px 12px 0;color:var(--d-fg3);font-size:11px}.dw-qelse span{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:var(--d-fg2)}',
'.dw-qelse .bq{padding:0;border:0;background:none;color:var(--d-accent);font:600 11px/1 var(--d-font)}.dw-qelse .x{width:16px;height:16px;padding:0;border:0;background:none;color:var(--d-fg3)}',
// The Plan toggle, the model picker's stars and refresh.
'.dw-ctl.plan[hidden]{display:none}.dw-ctl.plan{gap:5px;color:var(--d-fg2);font:500 12.5px/1 var(--d-font)}.dw-ctl.plan.on{color:var(--d-accent)}',
'.dw-mp .rail .fav{color:var(--d-fg3)}.dw-mp .rail .fav.on{color:var(--d-amber)}.dw-mp .rail .sep{width:24px;height:1px;margin:2px 0;background:var(--d-border)}',
'.dw-mp .rail button.on{position:relative}.dw-mp .rail button.on::after{content:"";position:absolute;right:-7px;top:8.5px;width:2.5px;height:15px;border-radius:1.25px;background:var(--d-accent)}',
'.dw-mp .ms .rf{width:22px;height:22px;padding:0;border:0;border-radius:6px;background:none;color:var(--d-fg3);display:inline-flex;align-items:center;justify-content:center}.dw-mp .ms .rf:hover{background:var(--d-hover);color:var(--d-fg2)}',
'.dw-mp .ms .rf.busy svg{animation:dw-rot 1s linear infinite}@keyframes dw-rot{to{transform:rotate(360deg)}}',
'.dw-mrow .st{width:22px;height:22px;margin:0 -6px 0 0;padding:0;border:0;background:none;color:var(--d-fg3);display:none;align-items:center;justify-content:center}.dw-mrow:hover .st,.dw-mrow .st.on{display:inline-flex}.dw-mrow .st.on{color:var(--d-amber)}',
// A row's name is `.n`, which the code colours' `#deck .n` (numbers) would paint.
'#deck .dw-mrow .n{color:inherit}',
'.dw-mrow.off{opacity:.45}.dw-mp .me svg{margin:0 auto 6px;color:var(--d-fg3)}.dw-mp .me{text-align:center}',
// Deck's tooltip (DeckShortcutTip).
'.dw-tip{position:fixed;z-index:60;display:flex;align-items:center;gap:6px;height:28px;box-sizing:border-box;padding:0 10px;border-radius:6px;background:#FBFBFB;color:#6E6E70;box-shadow:0 0 0 .5px rgba(0,0,0,.1),0 4px 12px rgba(0,0,0,.12);font:11px/1 var(--d-font);white-space:nowrap;pointer-events:none;opacity:0;transition:opacity .1s}',
'.dw-tip.kc{padding-right:6.5px}.dw-tip.show{opacity:1}html[data-appearance="dark"] .dw-tip{background:#2C2C2E;color:#A3A3A5;box-shadow:0 0 0 .5px rgba(0,0,0,.1),0 4px 12px rgba(0,0,0,.4)}',
'.dw-tip kbd{display:inline-flex;align-items:center;height:17px;padding:0 5px;border-radius:4.5px;box-shadow:inset 0 0 0 1px color-mix(in srgb,currentColor 22%,transparent);font:500 10px/1 var(--d-font)}',
// The folder sheets (DeckFolderSheets).
'.dw-sheet-scrim{position:absolute;inset:0;z-index:50;display:flex;align-items:flex-start;justify-content:center;padding-top:120px;background:rgba(0,0,0,.24)}html[data-appearance="dark"] .dw-sheet-scrim{background:rgba(0,0,0,.5)}',
'.dw-sheet{box-sizing:border-box;width:440px;padding:20px;border-radius:12px;background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border2),0 18px 50px rgba(0,0,0,.25)}.dw-sheet.wide{width:480px}',
'.dw-sheet .sh{display:flex;align-items:center;gap:8px;font:600 14px/1.3 var(--d-font);color:var(--d-fg)}.dw-sheet .sh svg{color:var(--d-amber)}.dw-sheet .sh .hl{margin-left:auto;display:inline-flex;align-items:center;gap:4px;color:var(--d-fg3);font:400 11.5px var(--d-font)}',
'.dw-sheet .sp{margin-top:12px;padding:8px 10px;border-radius:8px;background:var(--d-card);font:12px var(--d-mono);word-break:break-all}.dw-sheet .sm{margin-top:10px;color:var(--d-fg2);font-size:12px;line-height:1.5}',
'.dw-sheet .sb{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}.dw-sheet input{box-sizing:border-box;width:100%;margin-top:12px;padding:8px 10px;border:1px solid var(--d-border2);border-radius:8px;outline:0;background:var(--d-card);color:var(--d-fg);font:12.5px var(--d-mono)}',
'.dw-sheet input:focus{border:1.5px solid var(--d-accent);padding:7.5px 9.5px}.dw-sheet .sg{margin-top:6px;max-height:208px;overflow-y:auto}.dw-sheet .sgr{display:flex;align-items:center;gap:6px;height:26px;padding:0 8px;border-radius:6px;font:12px var(--d-mono);color:var(--d-fg)}.dw-sheet .sgr.sel{background:var(--d-sel)}.dw-sheet .sgr svg{color:var(--d-fg3)}',
'.dw-sheet .sn{margin-top:10px;color:var(--d-fg3);font-size:11px;line-height:1.4}'
];
Object.assign(GLYPH,{
  chevup:'<path d="M3 7.4L6 4.2l3 3.2"/>',
  listrect:'<rect x="1.2" y="2" width="9.6" height="8" rx="1.4"/><path d="M3.4 4.4h.2M3.4 6h.2M3.4 7.6h.2M5 4.4h3.6M5 6h3.6M5 7.6h3.6"/>',
  star:'<path d="M6 1.3l1.4 3 3.3.4-2.4 2.3.6 3.3L6 8.7 3.1 10.3l.6-3.3L1.3 4.7l3.3-.4z"/>',
  starfill:'<path class="f" d="M6 1.3l1.4 3 3.3.4-2.4 2.3.6 3.3L6 8.7 3.1 10.3l.6-3.3L1.3 4.7l3.3-.4z"/>',
  downcircle:'<circle class="f" cx="6" cy="6" r="5"/><path d="M6 3.4v4.6M4 6.2l2 2 2-2" style="stroke:var(--d-raised)"/>',
  pausefill:'<circle class="f" cx="6" cy="6" r="5"/><path d="M4.9 4.2v3.6M7.1 4.2v3.6" style="stroke:var(--d-raised)"/>',
  listnum:'<path d="M1.6 2.6l.8-.4v2.6M1.4 6.6h1.2l-1.2 1.6h1.3M4.6 3h5.8M4.6 6.2h5.8M4.6 9.4h5.8"/>',
  btw:'<path d="M1.4 2.2h5.2a.8.8 0 0 1 .8.8v2.8a.8.8 0 0 1-.8.8H3.6L2 7.8V6.6h-.6a.8.8 0 0 1-.8-.8V3a.8.8 0 0 1 .8-.8zM8.4 4.4h2.2a.8.8 0 0 1 .8.8v2.8a.8.8 0 0 1-.8.8H10v1.2L8.4 8.8H6.2a.8.8 0 0 1-.8-.8v-.6"/>',
  halfcircle:'<circle cx="6" cy="6" r="4.6"/><path class="f" d="M6 1.4a4.6 4.6 0 0 0 0 9.2z"/>',
  minuscircle:'<circle cx="6" cy="6" r="4.6"/><path d="M3.8 6h4.4"/>',
  lock:'<rect x="2.4" y="5.2" width="7.2" height="5.4" rx="1.2"/><path d="M4 5.2V3.8a2 2 0 0 1 4 0v1.4"/>',
  folderq:'<path d="M1.2 3.2a1 1 0 0 1 1-1h2.4l1 1.2h4.2a1 1 0 0 1 1 1v4.6a1 1 0 0 1-1 1H2.2a1 1 0 0 1-1-1z"/><path d="M5.2 5.6a.9.9 0 1 1 1.2.8c-.3.1-.4.3-.4.6"/><circle class="f" cx="6" cy="8.2" r=".4"/>'
});
var scr={},sideQ={},sideGone={},sideDrafts={},todoOpen={},planOpen={},inputDrafts={},chosen={};
function screenOf(p){return p&&scr[p]&&scr[p].j||{};}
// The screen is read again when the tab's state or to-dos change, and every 1.5 s while it waits on
// the user, a /btw answer streams or the app-server waits for an answer.
function fetchScreen(pane,force){
  if(!pane||pendingTab(pane)||!threadOf(pane))return;
  var r=scr[pane]||(scr[pane]={}),p=threadOf(pane).p,j=r.j||{};if(r.pin)return;
  var k=JSON.stringify([p.activity,p.since,p.todos,S(pane).hash]);
  var sq=sideQ[pane]||[],live=p.activity==='blocked'||!!j.gate||!!j.side||sq.some(function(q){return q.state==='asking'&&!q.waits||q.server&&(q.streaming&&!q.waits||q.panelOpen);})||!!(j.app_server&&j.app_server.pending_requests&&j.app_server.pending_requests.length);
  if(r.inflight&&Date.now()-(r.at||0)<STALL_MS||(!force&&r.k===k&&Date.now()-(r.at||0)<(live?1500:sq.some(function(q){return q.pane;})?3000:10000)))return;
  r.k=k;r.at=Date.now();r.inflight=true;var mine=r.at;
  P.api('POST',{action:'deckScreen',pane:pane}).then(function(n){
    if(r.at!==mine)return;
    r.inflight=false;var before=JSON.stringify(r.j||null);r.j=n;var changed=updateSide(pane,n);
    if(pane===cur&&(changed||JSON.stringify(n)!==before)){footEl._k=null;renderFootOnly();}
  }).catch(function(e){if(r.at===mine)r.inflight=false;P.log('deck:screen',e);});
}
// ── /btw (DeckStore+SideQuestions): the 3 newest per tab, the card shows the last ──
function sameQuestion(asked,shown){var sq=function(s){return String(s||'').replace(/\s+/g,'');},a=sq(asked),s=sq(shown);if(/…$/.test(s)){s=s.slice(0,-1);return !!s&&a.indexOf(s)===0;}return a===s;}
function unwrapRows(rows,width){var out='';rows.forEach(function(r,i){if(i)out+=rows[i-1].length>=width-1&&r?' ':'\n';out+=r;});return out;}
// The side chat of newer Claude Code versions (a pane at the terminal's right): its answers come with
// the conversation (`side_chat`, from the session's log, which has them once the main turn is over);
// the screen says that it answers.
function sameExchange(a,b){return !!a&&!!b&&a.question===b.question&&a.answer===b.answer&&a.count===b.count;}
function loggedSide(pane){var t=S(pane).t;return t&&t.side_chat||null;}
function updateSideChat(pane,list,chat){
  var log=loggedSide(pane),gone=sideGone[pane]||null,last=list[list.length-1],taken=false,th=threadOf(pane),act=th&&th.p.activity,busy=act==='working'||act==='blocked';
  function isGone(q,l){return !!gone&&(gone.logged?sameExchange(l,gone.logged):sameQuestion(gone.question,q));}
  function add(q){list.push(q);if(list.length>3)list.shift();last=q;}
  if(chat&&chat.answering&&chat.question&&!(last&&last.state==='asking'&&sameQuestion(last.question,chat.question))&&!(gone&&!gone.logged&&sameQuestion(gone.question,chat.question)))
    add({id:'btw-'+Date.now(),question:chat.question,askedAt:Date.now(),state:'asking',chat:true,logged:log});
  if(log&&log.answer){
    // Waits for another question than the one shown and answered: the side chat went on.
    var asking=last&&last.state==='asking',on=asking&&!sameExchange(log,last.logged)&&Date.now()-last.askedAt>5000;
    for(var i=list.length-1;i>=0&&!taken;i--){var q=list[i];if(sameExchange(log,q.logged)||!sameQuestion(q.question,log.question))continue;taken=true;q.chat=true;q.panelOpen=false;q.partial=false;q.answer=log.answer;q.state='answered';}
    var shown=chat&&!chat.answering&&chat.question&&sameQuestion(log.question,chat.question);
    if(!taken&&(!asking||on&&shown)&&(!log.followed||shown)&&!isGone(log.question,log))add({id:'btw-'+Date.now(),question:log.question,askedAt:Date.now(),state:'answered',chat:true,answer:log.answer});
  }
  if(last&&(chat||last.chat)&&last.state==='asking'){last.chat=true;last.panelOpen=false;
    if(last.waits&&!busy)last.over=Date.now();last.waits=busy;
    if(chat&&chat.unanswered&&!chat.answering&&sameQuestion(last.question,chat.question)||!busy&&Date.now()-(last.over||last.askedAt)>9e5)last.state='unanswered';}
}
// The other agents' (`side_question`): the server reads question and answer, wherever the agent
// keeps them, and says what became of it; one asked in the terminal gets a card too. `unread`: the
// terminal's server is older and does not.
function updateServerSide(pane,list,j){
  var s=j.side_question,gone=sideGone[pane],last=list[list.length-1],q=null;
  if(j.side_question===undefined&&!j.side_unread)return;
  // One just sent, which the server may not have when this was read.
  var fresh=last&&last.server&&!last.sid&&last.state==='asking'&&Date.now()-last.askedAt<15000;
  if(j.side_unread){if(last&&last.server&&last.state==='asking')last.state='terminalOnly';return;}
  if(s)q=list.filter(function(x){return x.sid===s.id;})[0]||(last&&last.server&&!last.sid&&sameQuestion(last.question,s.question)?last:null);
  if(!q){
    if(fresh)return;
    if(last&&last.server&&last.state==='asking')last.state='unanswered';
    if(!s||s.followed&&!s.panel_open||gone&&(gone.sid?gone.sid===s.id:sameQuestion(gone.question,s.question)))return;
    q={id:'btw-'+s.id,question:s.question,askedAt:Date.now(),server:true};list.push(q);if(list.length>3)list.shift();
  }
  // What was asked before it is over, whatever the terminal still shows of it.
  list.forEach(function(x){if(x!==q&&x.server)x.panelOpen=x.streaming=false;});
  q.sid=s.id;q.state=s.state;q.answer=s.answer;q.md=!!s.markdown;q.named=s.named;q.partial=!!s.partial;q.streaming=!!s.streaming;q.panelOpen=!!s.panel_open;
}
// Of a server that tells side chats whole (`side_chats`, Claude Code's too): the one card there is
// stands for what the terminal shows, and goes with it; or for a question just sent.
function mirrorSide(pane,list,s){
  var gone=sideGone[pane],last=list[list.length-1],sent=last&&last.server&&!last.sid?last:null,card=null,now=Date.now();
  // Taken away before the terminal had it: closed there as soon as it has.
  if(gone&&!gone.sid){if(now-gone.at>15000)delete sideGone[pane];else if(s&&sameQuestion(gone.question,s.question)){gone.sid=s.id;forgetSide(pane,s.id);}}
  if(s&&gone&&gone.sid===s.id)s=null;
  var known=s&&list.filter(function(x){return x.sid===s.id;})[0]||null;
  if(sent){
    if(s&&!known&&sameQuestion(sent.question,s.question))card=sent;
    // The terminal may show the one before until then.
    else if(now-sent.askedAt<15000)return;
    else if(!s){if(sent.state==='asking')sent.state='unanswered';card=sent;}
  }
  if(!card&&s&&(known||s.chat||!s.followed||s.panel_open))card=known||{id:'btw-'+s.id,question:s.question,askedAt:now,server:true};
  if(card&&s)takeSide(card,s);
  list.length=0;if(card)list.push(card);
}
function takeSide(q,s){
  q.sid=s.id;q.state=s.state;q.answer=s.answer;q.md=!!s.markdown;q.named=s.named;q.partial=!!s.partial;q.streaming=!!s.streaming;q.panelOpen=!!s.panel_open;
  q.pane=!!s.chat;q.asks=!!s.asks;q.waits=s.waits||false;q.exchanges=s.exchanges||null;if(s.chat)q.question=s.question;
}
// What an action on it answered is newer than a read on its way.
function sideTold(pane,j){
  var r=scr[pane]||(scr[pane]={});r.at=0;r.inflight=false;
  if(j&&j.side_question!==undefined&&!r.pin){if(r.j)r.j.side_question=j.side_question;mirrorSide(pane,sideQ[pane]=sideQ[pane]||[],j.side_question);}
  if(pane===cur){footEl._k=null;renderFootOnly();}
}
function forgetSide(pane,sid){
  function stays(why){delete sideGone[pane];toast(T(why==='blocked'?'The agent is waiting for you to handle something; close this once that is done':'The side chat in the terminal could not be closed; close it there'),true,5000);}
  P.api('POST',{action:'deckSideClose',pane:pane,id:sid,forget:true}).then(function(j){if(j.refused)stays(j.refused);sideTold(pane,j);})
    .catch(function(e){P.log('deck:side',e);stays();sideTold(pane);});
}
var SIDE_REFUSED={gone:'Not sent: this side chat is closed in the terminal',blocked:'The agent is waiting for you to handle something; ask on once that is done',
  input:'Not sent: the side chat’s input box in the terminal could not be used',unsent:'Not sent: the agent did not take it, and it still stands in the side chat’s input box in the terminal'};
function askOn(pane,q,text){
  if(q.sending||!q.asks||!text)return;
  q.sending=text;delete sideDrafts[pane];footEl._k=null;renderFootOnly();
  function back(why){if(!sideDrafts[pane])sideDrafts[pane]=text;toast(T(why),true,6000);}
  P.api('POST',{action:'deckSideAsk',pane:pane,id:q.sid,text:text}).then(function(j){q.sending=null;if(j.refused)back(SIDE_REFUSED[j.refused]||SIDE_REFUSED.input);sideTold(pane,j);})
    .catch(function(e){P.log('deck:side',e);q.sending=null;back('It may not have been sent: look at the terminal before you send it again');sideTold(pane);});
}
// Returns true when a card changed.
function updateSide(pane,j){
  var list=sideQ[pane]=sideQ[pane]||[],panel=j.side,before=JSON.stringify(list);
  if(j.side_chats){mirrorSide(pane,list,j.side_question);return JSON.stringify(list)!==before;}
  updateServerSide(pane,list,j);if(j.agent&&j.agent!=='claude')return JSON.stringify(list)!==before;
  updateSideChat(pane,list,j.side_chat);
  // A panel opened in the terminal itself gets a card too.
  // (Not one whose card was just removed, while its panel closes.)
  if(panel&&panel.selected&&!sameQuestion(sideGone[pane]&&sideGone[pane].question||'',panel.selected)&&!list.some(function(q){return sameQuestion(q.question,panel.selected);})){list.push({id:'btw-'+Date.now(),question:panel.selected,askedAt:Date.now(),state:'asking',panelOpen:true});if(list.length>3)list.shift();}
  var q=list[list.length-1];
  if(q&&!q.chat){
    if(!panel){if(q.closed||q.seen||Date.now()-q.askedAt>5000){if(q.panelOpen){q.panelOpen=false;if(q.state==='asking')q.state='unanswered';}}}
    else if(sameQuestion(q.question,panel.selected)){q.panelOpen=true;q.seen=true;
      if(!panel.answering&&panel.rows&&panel.rows.length){q.answer=unwrapRows(panel.rows,panel.width||80);q.partial=!!panel.more_below;q.state='answered';}}
  }
  return JSON.stringify(list)!==before;
}
function askSide(pane,th,text){
  // Claude Code's is read by the server too, unless its host's is older.
  var list=sideQ[pane]=sideQ[pane]||[],server=curAgentId(th,null)!=='claude'||!th.s.host||!!screenOf(pane).side_chats,remote=!server;
  delete sideGone[pane];
  list.push({id:'btw-'+Date.now(),question:text.replace(/^\/btw\s+/,''),askedAt:Date.now(),state:remote?'terminalOnly':'asking',server:server,panelOpen:!remote&&!server,logged:loggedSide(pane)});if(list.length>3)list.shift();
  footEl._k=null;renderFootOnly();
  P.api('POST',{action:'deckSend',pane:pane,text:text}).then(function(j){toldLeft(j);setTimeout(function(){fetchScreen(pane,true);},500);})
    .catch(function(e){list.pop();footEl._k=null;renderFootOnly();if(pane===cur&&!ta.value){ta.value=text;autosize();syncSend();}failToast(e);});
}
function closeSidePanel(pane,then){
  var q=(sideQ[pane]||[]).slice(-1)[0],th=threadOf(pane);
  if(q&&q.server){q.panelOpen=false;P.api('POST',{action:'deckSideClose',pane:pane,id:q.sid||''}).then(function(){fetchScreen(pane,true);}).catch(function(e){failToast(e);fetchScreen(pane,true);});return;}
  keys(' ');if(q){q.closed=true;}setTimeout(function(){fetchScreen(pane,true);if(then)then();},150);}
// A side chat's card stays on the page from one look to the next, for the field in it (its focus, an
// input method's text); only what was said is drawn again.
var chatCard=null;
function sideChatCard(q,pane){
  var c=chatCard,key=pane+'|'+q.id;
  if(!c||c.key!==key){
    c=chatCard={key:key,el:el('div','dw-side-card'),said:el('div','sc')};
    var h=el('div','sh'),x=el('button','x');h.appendChild(svg('btw',12));h.appendChild(el('b',null,T('By the way')));
    x.type='button';x.appendChild(svg('xmark',10));setTip(x,'Close, here and in the terminal');
    x.addEventListener('click',function(){dropSide(pane,c.q);});h.appendChild(x);
    var row=c.row=el('div','sk'),f=c.field=el('textarea'),b=el('button','dw-send');f.rows=1;f.placeholder=T('Ask on…');f.setAttribute('aria-label',T('Ask on in the side chat'));f.setAttribute('enterkeyhint',ui.phone?'enter':'send');
    b.type='button';b.appendChild(svg('up',11));setTip(b,'Send','Enter');
    c.fit=function(){f.style.height='auto';var tall=f.scrollHeight+2;f.style.height=f.value?tall+'px':'';b.disabled=!f.value.trim()||!!c.q.sending;};
    function go(){var text=f.value.trim();if(!text||c.q.sending)return;f.value='';askOn(pane,c.q,text);}
    f.addEventListener('input',function(){if(f.value)sideDrafts[pane]=f.value;else delete sideDrafts[pane];c.fit();});
    f.addEventListener('keydown',function(e){e.stopPropagation();if(e.isComposing||e.keyCode===229)return;
      if(e.key==='Enter'&&!e.shiftKey&&!e.altKey&&!e.ctrlKey&&!ui.phone){e.preventDefault();go();}else if(e.key==='Escape'){e.preventDefault();focusComposer();}});
    // The keyboard of a phone stays up.
    b.addEventListener('pointerdown',function(e){e.preventDefault();});b.addEventListener('click',go);
    row.appendChild(f);row.appendChild(b);c.el.appendChild(h);c.el.appendChild(c.said);c.el.appendChild(row);
  }
  c.q=q;
  var said=(q.exchanges||[]).slice(),end=said[said.length-1];
  if(q.sending&&!(end&&end.state==='asking'&&sameQuestion(q.sending,end.question)))said.push({question:q.sending,state:'asking'});
  var k=JSON.stringify([said,q.waits]);
  if(c.k!==k){
    c.k=k;c.said.textContent='';
    said.forEach(function(e){var one=el('div','se');sideSaid(one,{question:e.question,state:e.state,answer:e.answer,named:e.named,md:true,waits:q.waits,server:true,pane:true},pane);c.said.appendChild(one);});
    // From the latest question on, once it stands on the page.
    c.moved=true;
  }
  c.row.style.display=q.asks?'':'none';
  var draft=sideDrafts[pane]||'';if(c.field.value!==draft)c.field.value=draft;
  return c;
}
function chatCardShown(){var c=chatCard;if(!c||!c.el.isConnected)return;c.fit();if(c.moved){c.moved=false;var last=c.said.lastChild;if(last)c.said.scrollTop+=last.getBoundingClientRect().top-c.said.getBoundingClientRect().top;}}
function dropSide(pane,q){
  var l=sideQ[pane]||[],i=l.indexOf(q);if(i>=0)l.splice(i,1);
  sideGone[pane]={question:q.question,sid:q.sid,at:Date.now(),logged:q.chat&&q.state==='answered'?loggedSide(pane):null};
  if(q.server&&screenOf(pane).side_chats){if(q.sid)forgetSide(pane,q.sid);}
  else if(q.panelOpen&&q.state!=='terminalOnly')closeSidePanel(pane);
  footEl._k=null;renderFootOnly();
}
function sideCard(q,pane){
  var card=el('div','dw-side-card'),h=el('div','sh');h.appendChild(svg('btw',12));h.appendChild(el('b',null,T('By the way')));
  var x=el('button','x');x.type='button';x.appendChild(svg('xmark',10));setTip(x,q.panelOpen&&q.state!=='terminalOnly'?'Close, here and in the terminal':'Remove this card');
  x.addEventListener('click',function(){dropSide(pane,q);});h.appendChild(x);
  card.appendChild(h);sideSaid(card,q,pane);
  return card;
}
function sideSaid(card,q,pane){
  // At the right in a bubble, as the conversation shows a prompt; a long one is cut at six lines.
  var sq=el('div','sq');sq.appendChild(el('span',null,q.question));if(q.question.length>120||q.question.indexOf('\n')>=0)sq.title=q.question;card.appendChild(sq);
  if(q.state==='asking'&&q.waits)card.appendChild(el('div','ss',T(q.waits==='first_message'?'The answer shows here after the conversation’s first message; the terminal has it sooner':'The answer shows here once this turn is over; the terminal has it sooner')));
  else if(q.state==='asking'){var s=el('div','ss');s.appendChild(el('span','dw-spin mini'));s.appendChild(el('span',null,T('Answering…')));card.appendChild(s);}
  else if(q.state==='terminalOnly')card.appendChild(el('div','ss',T('The answer only shows in this tab’s terminal')));
  else if(q.state==='unanswered'&&q.waits==='first_message')card.appendChild(el('div','ss',fmt('{0} takes side questions only after the conversation’s first message; ask it again then',agentName(S(pane).t,threadOf(pane)))));
  else if(q.state==='unanswered')card.appendChild(el('div','ss',q.server&&(q.pane||curAgentId(threadOf(pane),null)==='codex')?fmt('{0} gave no answer; ask it again',agentName(S(pane).t,threadOf(pane))):T(q.chat?'Claude gave no answer; ask it again':'The answer panel closed before Fugue Agents read the answer')));
  else{if(q.chat||q.md){var sa=el('div','sa md');sa.appendChild(C.markdown(q.answer||'',pane,(q.server?q:loggedSide(pane)||{}).named));card.appendChild(sa);}else card.appendChild(el('div','sa',q.answer||''));if(q.partial)card.appendChild(el('div','ss',T('The answer is longer than the terminal panel; this is the part read so far')));}
}
// ── The to-do card (DeckTodoCard, AgentTodoCardRule) ──
var TODO_ICON={completed:'checkfill',in_progress:'halfcircle',pending:'circ',cancelled:'minuscircle'};
function todoCard(pane,todos,crowded){
  var list=todos&&todos.list;if(!list)return null;
  var items=(list.items||[]).filter(function(i){return i.status!=='cancelled';});if(!items.length)return null;
  var turn=todos.turn||0,done=list.total>0&&list.done>=list.total;
  if(done&&turn>list.turn)return null;
  var key=tkeyOf(pane),user=todoOpen[key],folded=user!=null?!user:(crowded||done||turn>list.turn||items.length>5);
  var card=el('div','dw-todo-card'+(done?' done':'')),h=el('button','th');h.type='button';
  h.appendChild(svg(done?'checkfill':'checklist',11));h.appendChild(el('span',null,T(done?'All Done':'To-dos')));h.appendChild(el('span','cnt',list.done+'/'+list.total));
  var bar=el('span','bar'),fill=el('i');fill.style.width=Math.round(100*list.done/Math.max(1,list.total))+'%';bar.appendChild(fill);h.appendChild(bar);
  var head=list.current||((items.filter(function(i){return i.status==='in_progress';})[0]||{}).active_text)||((items.filter(function(i){return i.status==='pending';})[0]||{}).text);
  if(folded&&!done&&head){var hl=el('span','hl');hl.appendChild(svg('halfcircle',9));hl.appendChild(el('span',null,head));h.appendChild(hl);}
  if(!folded){var hb=el('span','hist',T('View Change History'));hb.setAttribute('role','button');hb.addEventListener('click',function(e){e.stopPropagation();todoHistory(pane,hb);});h.appendChild(hb);}
  var ch=el('span','chev');ch.appendChild(svg(folded?'right':'chevdown',9));h.appendChild(ch);
  h.addEventListener('click',function(){todoOpen[key]=folded;footEl._k=null;renderFootOnly();});
  card.appendChild(h);
  if(!folded){var box=el('div','items');items.forEach(function(i){var r=el('div','it '+i.status);r.appendChild(svg(TODO_ICON[i.status]||'circ',10));r.appendChild(el('span',null,i.status==='in_progress'&&i.active_text||i.text));box.appendChild(r);});card.appendChild(box);
    if(list.explanation)card.appendChild(el('div','ex',list.explanation));}
  return card;
}
function tkeyOf(pane){var x=threadOf(pane);return x?tkey(x):pane;}
var TODO_SUMMARY={add:'Added',remove:'Removed',completed:'Completed',in_progress:'Started',cancelled:'Cancelled',pending:'Reopened'};
function todoHistory(pane,anchor){
  var old=root.querySelector('.dw-hpop');if(old){old.remove();return;}
  var pop=el('div','dw-hpop');pop.appendChild(el('b',null,T('To-do Change History')));var body=el('div','hl');body.appendChild(el('div','e',T('Reading…')));pop.appendChild(body);root.appendChild(pop);
  var r=anchor.getBoundingClientRect();pop.style.left=Math.max(8,Math.min(window.innerWidth-348,r.right-340))+'px';pop.style.bottom=(window.innerHeight-r.top+6)+'px';
  function away(e){if(!pop.contains(e.target)){pop.remove();document.removeEventListener('mousedown',away,true);}}
  setTimeout(function(){document.addEventListener('mousedown',away,true);},0);
  P.api('POST',{action:'deckTodos',pane:pane}).then(function(j){
    body.textContent='';var h=(j.history||[]).slice().reverse();
    if(!j.supported&&!j.todos){body.appendChild(el('div','e',T('This tab has no to-dos')));return;}
    if(!h.length){body.appendChild(el('div','e',T('No changes in this session yet')));return;}
    h.forEach(function(c){var row=el('div','hr'),d=new Date(c.at_ms);row.appendChild(el('time',null,('0'+d.getHours()).slice(-2)+':'+('0'+d.getMinutes()).slice(-2)));
      var to=c.to||'remove';row.appendChild(svg(TODO_ICON[c.to]||'minuscircle',9));row.appendChild(el('span','sm',T(TODO_SUMMARY[c.from==null?'add':to]||'')));row.appendChild(el('span','tx',c.text));body.appendChild(row);});
  }).catch(function(e){body.textContent='';body.appendChild(el('div','e',fmt('Could not read the change history: {0}',G._wbWhy(e))));});
}
// ── The app-server's plan (turn/plan/updated): 执行计划 ──
function planCard(pane,steps,crowded){
  var done=steps.filter(function(s){return s.status==='completed';}).length,key=tkeyOf(pane),folded=planOpen[key]!=null?!planOpen[key]:crowded;
  var card=el('div','dw-plan'),h=el('button','th');h.type='button';var ic=svg('checklist',11);ic.style.color='var(--d-accent)';h.appendChild(ic);h.appendChild(el('span',null,T('Execution Plan')));h.appendChild(el('span','cnt',done+'/'+steps.length));
  var now=steps.filter(function(s){return s.status==='in_progress';})[0];if(folded&&now)h.appendChild(el('span','hl',now.step));
  var ch=el('span','chev');ch.appendChild(svg(folded?'right':'chevdown',9));h.appendChild(ch);h.addEventListener('click',function(){planOpen[key]=folded;footEl._k=null;renderFootOnly();});card.appendChild(h);
  if(!folded){var box=el('div','items');steps.forEach(function(s){var r=el('div','it '+s.status);if(s.status==='in_progress')r.appendChild(el('span','dw-spin mini'));else r.appendChild(svg(s.status==='completed'?'checkfill':'circ',10));r.appendChild(el('span',null,s.step));box.appendChild(r);});card.appendChild(box);}
  return card;
}
// ── Interstitials and Claude Code's session dialogs (DeckComposerView's interstitial card) ──
var GATE_TITLE={folder_trust:'Agent is asking whether to trust this folder',hooks_review:'Agent has new or changed hooks waiting for review',update_available:'Agent has an update available',session_paused:'Agent paused this session',choice:'Agent is waiting for you to choose',permission:'Agent is asking for your permission'};
var GATE_ICON={folder_trust:'shield',hooks_review:'shield',update_available:'downcircle',session_paused:'pausefill',choice:'listnum',permission:'shield'};
function gateTitle(g,agent){return T(GATE_TITLE[g.kind]||GATE_TITLE.choice).replace(/^Agent/,agent);}
function gateSubject(g,agent){return g.heading||gateTitle(g,agent);}
function linkify(node,text){String(text||'').split(/(https?:\/\/[^\s)]+)/).forEach(function(part,i){if(i%2){var a=el('a',null,part);a.href=part;a.target='_blank';a.rel='noopener';node.appendChild(a);}else if(part)node.appendChild(document.createTextNode(part));});return node;}
function interstitialCard(g,agent,pane){
  var asks=g.kind==='permission',amber=asks||g.kind==='folder_trust'||g.kind==='hooks_review',card=el('div','dw-gate'+(amber?' amber':'')),h=el('div','gh');
  h.appendChild(svg(GATE_ICON[g.kind]||'listnum',12));h.appendChild(el('span',null,gateTitle(g,agent)));card.appendChild(h);
  if(g.heading)card.appendChild(el('div','ghd',g.heading));
  // What a request is about is a command, a path, a patch.
  if(g.message||!asks)card.appendChild(linkify(el('div',asks?'gc':'gm'),g.message));
  if(g.details){var dd=el('div','gd');dd.appendChild(document.createTextNode(T('Details')+' '));dd.appendChild(el('code',null,g.details));card.appendChild(dd);}
  var session=g.kind==='session_paused'||g.kind==='choice',opts=g.options||[],labels=opts.map(function(o){return o.label;});
  var primary=session||asks?g.highlighted:g.kind==='update_available'?opts.findIndex(function(o){return o.role==='skip';}):opts.findIndex(function(o){return o.role==='accept';});
  var row=el('div','gb'+(opts.length>3||labels.join('').length>60?' col':''));
  opts.forEach(function(o,i){
    var b=el('button','dw-gbtn'+(i===primary?'':o.role==='decline'?' decl':' sec'),session?(i+1)+'. '+o.label:asks?o.label.replace(/\s*\((?:(?:esc|enter|tab|shift\+tab|.)(?: or |(?=\))))+\)$/,''):o.label);b.type='button';
    b.disabled=!o.hotkey&&g.highlighted==null||chosen[pane]===JSON.stringify(labels);
    b.addEventListener('click',function(){chooseOption(pane,i,labels,g.message);});row.appendChild(b);
  });
  card.appendChild(row);
  card.appendChild(el('div','gn',T(g.kind==='update_available'?'The options match the terminal’s; Fugue Agents presses the matching key for you.':session?'Fugue Agents won’t choose for you; a click selects the same item in the terminal.':'This is a safety confirmation; Fugue Agents won’t choose for you. The options match the terminal’s.')));
  return card;
}
function chooseOption(pane,index,labels,message){
  chosen[pane]=JSON.stringify(labels);footEl._k=null;renderFootOnly();
  P.api('POST',{action:'deckChoose',pane:pane,index:index,labels:labels,message:message}).then(function(){setTimeout(function(){delete chosen[pane];fetchScreen(pane,true);S(pane).hash='';fetchNow();},300);})
    .catch(function(e){delete chosen[pane];footEl._k=null;renderFootOnly();var k=e&&e.message;
      toast(k==='changed'?T('The prompt in the terminal has changed; choose in the terminal'):k==='remote'?T('This terminal can’t be driven remotely; choose in the terminal'):fmt('Could not send the keys: {0}',G._wbWhy(e)),true);});
}
// ── The hosted app-server's requests (Codex / TRAE): approvals and questions ──
var REQ_HEAD={command:'Requests to run a terminal command',file_change:'Requests to change workspace files',permissions:'Requests permissions outside the sandbox'};
function permSummary(p){
  var out=[];if(p&&p.fileSystem){var fs=p.fileSystem;if(fs.write&&fs.write.length)out.push(fmt('Write {0}',fs.write.join(', ')));if(fs.read&&fs.read.length)out.push(fmt('Read {0}',fs.read.join(', ')));if(!out.length)out.push(T('File system access'));}
  if(p&&p.network)out.push(T(p.network.enabled===false?'Network (off)':'Network access'));
  return out.join('；')||T('Extra permissions');
}
function appApprovalCard(req,provider,pane){
  var card=el('div','dw-gate amber'),h=el('div','gh');h.appendChild(svg('shield',12));h.appendChild(el('span',null,provider+' · '+T(REQ_HEAD[req.kind]||REQ_HEAD.command)));card.appendChild(h);
  var detail=req.kind==='command'?(req.command||req.reason||T('Run a command')):req.kind==='file_change'?(req.reason||(req.cwd?fmt('Granted folder: {0}',req.cwd):T('Apply a file patch'))):permSummary(req.permissions);
  card.appendChild(el('div','gc',detail));
  var reason=req.kind==='command'?req.reason:req.kind==='file_change'&&req.reason?req.cwd:null;if(reason&&reason!==detail)card.appendChild(el('div','gr',reason));
  var row=el('div','gb');
  [['accept','Allow Once',''],['accept_for_session','Allow for This Session',' sec'],['decline','Decline',' deny']].forEach(function(c){
    var b=el('button','dw-gbtn'+c[2],T(c[1]));b.type='button';b.addEventListener('click',function(){respondApp(pane,{request_id:req.id,decision:c[0]});});row.appendChild(b);});
  card.appendChild(row);return card;
}
function appInputCard(req,provider,pane){
  var st=inputDrafts[pane];if(!st||st.id!==JSON.stringify(req.id))st=inputDrafts[pane]={id:JSON.stringify(req.id),sel:req.questions.map(function(q){return q.options&&q.options.length?0:-1;}),text:req.questions.map(function(){return '';})};
  var card=el('div','dw-gate'),h=el('div','gh');h.appendChild(svg('qbubble',11));h.appendChild(el('span',null,provider));card.appendChild(h);var list=el('div','gq');
  req.questions.forEach(function(q,qi){var box=el('div'),qr=el('div','qr');if(q.header)qr.appendChild(el('span','qhd',q.header));qr.appendChild(el('div','qq',q.question));box.appendChild(qr);
    var opts=el('div','qo');(q.options||[]).forEach(function(o,oi){var on=st.sel[qi]===oi,b=el('button','dw-opt'+(on?' on':''));b.type='button';b.appendChild(svg(on?'radio':'circ',12));var tx=el('span');tx.appendChild(el('b',null,o.label));if(o.description)tx.appendChild(el('small',null,o.description));b.appendChild(tx);
      b.addEventListener('click',function(){st.sel[qi]=oi;footEl._k=null;renderFootOnly();});opts.appendChild(b);});box.appendChild(opts);
    if(q.is_other||!(q.options||[]).length){var ow=el('input','ow');ow.type=q.is_secret?'password':'text';ow.placeholder=T('Or type a custom reply…');ow.value=st.text[qi];ow.addEventListener('input',function(){st.text[qi]=ow.value;});
      // Return sends what was typed (DeckUserInputCard); in an empty field it is not an answer.
      ow.addEventListener('keydown',function(e){e.stopPropagation();if(e.key==='Enter'&&!e.isComposing&&ow.value.trim()){e.preventDefault();st.text[qi]=ow.value;sb.click();}});box.appendChild(ow);}
    list.appendChild(box);});
  card.appendChild(list);var f=el('div','gf');f.appendChild(el('span','nt'));var sb=el('button','dw-gbtn',T('Submit Reply'));sb.type='button';f.appendChild(sb);card.appendChild(f);
  sb.addEventListener('click',function(){var answers={};req.questions.forEach(function(q,qi){var t=st.text[qi].trim(),o=(q.options||[])[st.sel[qi]];answers[q.id]=[t||(o&&o.label)||'ok'];});respondApp(pane,{request_id:req.id,answers:answers});});
  return card;
}
function respondApp(pane,body){
  P.api('POST',Object.assign({action:'deckAppServer',pane:pane,op:'respond'},body)).then(function(){delete inputDrafts[pane];fetchScreen(pane,true);S(pane).hash='';setTimeout(fetchNow,300);})
    .catch(function(e){toast(fmt('Authorization failed: {0}',G._wbWhy(e)),true);});
}
// ── Quotes waiting in another thread's composer (DeckStore.quotesWaitingElsewhere) ──
function quotesElsewhere(){return Object.keys(comp.quotes).filter(function(k){return k!==cur&&comp.quotes[k].length;}).sort();}
function renderQuotesElsewhere(){
  var old=compEl.querySelector('.dw-qelse');if(old)old.remove();var keys0=quotesElsewhere();if(!cur||!keys0.length||pendingTab(cur)&&false)return;
  var n=0;keys0.forEach(function(k){n+=comp.quotes[k].length;});
  function from(k){var x=threadOf(k),t=x&&(x.tab.title||x.p.title);return t?'「'+t+'」':T('another conversation');}
  var who=keys0.length>1?fmt2('{0} and {1} other conversations',from(keys0[0]),keys0.length,''):from(keys0[0]);
  var strip=el('div','dw-qelse');strip.appendChild(svg('textquote',10.5));strip.appendChild(el('span',null,fmt2('{0} has {1} unsent quotes',who,n,'')));
  var b=el('button','bq',T('Quote Here'));b.type='button';setTip(b,'Move these quotes here and send them with this message to the current agent');
  b.addEventListener('click',function(){var mine=quotesOf(cur);keys0.forEach(function(k){comp.quotes[k].forEach(function(q){if(!mine.some(function(m){return m.text===q.text;}))mine.push(q);});comp.quotes[k]=[];});footEl._k=null;renderFootOnly();focusComposer();});
  var x=el('button','x');x.type='button';x.appendChild(svg('xmark',9));setTip(x,'Discard these quotes');x.addEventListener('click',function(){keys0.forEach(function(k){comp.quotes[k]=[];});footEl._k=null;renderFootOnly();});
  strip.appendChild(b);strip.appendChild(x);compEl.insertBefore(strip,compEl.firstChild);
}
// The cards over the composer, in Deck's order: plan or to-dos, one gate card, /btw.
function renderScreenCards(t,agent,th,keep){
  var j=screenOf(cur),as=j.app_server,reqs=as&&as.pending_requests||[],provider=as&&(as.provider==='traex'?'TRAE':'Codex');
  var q=t&&t.pending_question&&t.pending_question.questions&&t.pending_question.questions.length&&!(qstate[cur]&&qstate[cur].sent===t.pending_question.tool_use_id)?t.pending_question:null;
  var input=reqs.filter(function(r){return r.kind==='user_input'&&r.questions&&r.questions.length;})[0],approve=reqs.filter(function(r){return r.kind==='command'||r.kind==='file_change'||r.kind==='permissions';})[0];
  var legacy=t&&t.approval&&t.approval.choices&&t.approval.choices.length&&!t.approval.choices.some(function(c){return /^app_server:/.test(c.sequence||'');})?t.approval:null;
  var qa=q&&q.picker_kind&&{cursor:'Cursor',codex:'Codex',traex:'TRAE',agy:'Antigravity',codex_async:'Codex',traex_async:'TRAE'}[q.picker_kind]||agent;
  // A permission dialog has the keyboard, whatever question the log still holds.
  var asks=!approve&&j.gate&&j.gate.kind==='permission';
  var gate=input?appInputCard(input,provider,cur):q&&!asks?questionCard(q,qa):approve?appApprovalCard(approve,provider,cur):j.gate?interstitialCard(j.gate,agent,cur):legacy?approvalCard(legacy):null;
  var side=(sideQ[cur]||[]).slice(-1)[0],crowded=!!gate||!!side;
  var top=as&&as.plan&&as.plan.length?planCard(cur,as.plan,crowded):todoCard(cur,j.todos,crowded);
  if(top)cardsEl.insertBefore(top,keep);if(gate)cardsEl.insertBefore(gate,keep);if(side&&!keep)cardsEl.appendChild(sideCard(side,cur));
}

// ── Deck's tooltip (DeckShortcutTip): the title and its keys in a small card 5 pt under the
// control, after 0.72 s (0.05 s right after another); a long or multi-line text is the browser's ──
var tipEl=null,tipT=0,tipFor=null,tipHid=0;
function tipShow(node){
  if(ui.phone)return;
  if(!tipEl){tipEl=el('div','dw-tip');root.appendChild(tipEl);}
  var t=node.getAttribute('data-tip'),k=node.getAttribute('data-keys');tipEl.textContent='';tipEl.appendChild(el('span',null,t));tipEl.classList.toggle('kc',!!k);if(k)tipEl.appendChild(el('kbd',null,k));
  var r=node.getBoundingClientRect(),w=tipEl.offsetWidth;w+=w%2;var x=Math.max(4,Math.min(window.innerWidth-4-w,r.left+r.width/2-w/2)),y=r.bottom+5;if(y+28>window.innerHeight-4)y=r.top-5-28;
  tipEl.style.left=Math.round(x)+'px';tipEl.style.top=Math.round(y)+'px';tipEl.classList.add('show');tipFor=node;
}
function tipHide(){clearTimeout(tipT);tipT=0;if(tipEl&&tipFor){tipEl.classList.remove('show');tipHid=Date.now();}tipFor=null;}
function installTips(){
  root.addEventListener('mouseover',function(e){var n=e.target.closest&&e.target.closest('[data-tip]');if(!n||n===tipFor)return;
    clearTimeout(tipT);if(tipFor){tipShow(n);return;}tipT=setTimeout(function(){if(n.isConnected)tipShow(n);},Date.now()-tipHid<500?50:720);});
  root.addEventListener('mouseout',function(e){var n=e.target.closest&&e.target.closest('[data-tip]');if(n&&!(e.relatedTarget&&n.contains(e.relatedTarget)))tipHide();});
  ['mousedown','keydown','wheel'].forEach(function(ev){root.addEventListener(ev,tipHide,true);});
}

// ── A new conversation's folder (DeckFolderSheets): checked before the agent starts there; a
// missing one can be created, any can be changed. What was typed stays in the composer. ──
function folderGate(d,go,held){
  if(d.host||!d.cwd){go();return;}
  P.api('POST',{action:'deckFolder',path:d.cwd}).then(function(j){
    if(j.exists&&j.is_dir&&j.readable){go();return;}
    if(held)held();folderSheet(d,j,go);
  }).catch(function(e){P.log('deck:folder',e);go();});
}
function sheet(wide){var scrim=el('div','dw-sheet-scrim'),box=el('div','dw-sheet'+(wide?' wide':''));scrim.appendChild(box);root.appendChild(scrim);
  function close(){scrim.remove();document.removeEventListener('keydown',key,true);focusComposer();}
  function key(e){if(e.key==='Escape'){e.preventDefault();e.stopPropagation();close();}}
  document.addEventListener('keydown',key,true);return {box:box,close:close};}
function sbtn(label,primary,fn){var b=el('button','dw-gbtn'+(primary?'':' sec'),T(label));b.type='button';b.addEventListener('click',fn);return b;}
function folderSheet(d,info0,go){
  var host=T('This Mac'),s=sheet(false),missing=!info0.exists,kind=missing?'missing':!info0.is_dir?'file':'unreadable',p=shortPath(info0.path||d.cwd);
  var h=el('div','sh');h.appendChild(svg(missing?'folderq':'warn',16));h.appendChild(el('span',null,fmt(missing?'The folder does not exist on {0}':kind==='file'?'This is not a folder on {0}':'Can’t read this folder on {0}',host)));s.box.appendChild(h);
  s.box.appendChild(el('div','sp',p));
  s.box.appendChild(el('div','sm',fmt2(missing?'{0} does not exist on {1}. You can create it and open it, or change the path; the message in the composer stays.':kind==='file'?'{0} exists on {1} but is not a folder. Change the path; the message in the composer stays.':'{0} on {1} can’t be read. Change the path; the message in the composer stays.',p,host,'')));
  if(info0.held)s.box.appendChild(el('div','sm',G._wbWhy({message:'held'})));
  var row=el('div','sb');row.appendChild(sbtn('Cancel',false,s.close));
  row.appendChild(sbtn('Change Path',!missing,function(){s.close();pathSheet(d,go);}));
  if(missing){var cr=sbtn('Create and Open',true,function(){cr.disabled=true;cr.textContent=T('Creating…');
    P.api('POST',{action:'deckFolder',path:d.cwd,create:true}).then(function(j){if(j.exists&&j.is_dir){s.close();go();}else throw {message:'create'};})
      .catch(function(e){cr.disabled=false;cr.textContent=T('Create and Open');toast(fmt2('Couldn’t create {0} on {1}: {2}',p,host,G._wbWhy(e,{create:T('Failed')})),true);});});row.appendChild(cr);
    setTimeout(function(){cr.focus();},0);}
  s.box.appendChild(row);
}
function pathSheet(d,go){
  var s=sheet(true),h=el('div','sh');h.appendChild(el('span',null,T('Open Folder')));var hl=el('span','hl');hl.appendChild(svg(d.host?'globe':'laptop',10.5));hl.appendChild(el('span',null,d.host?(hostOf(d.host)||{}).name||d.host:T('This Mac')));h.appendChild(hl);s.box.appendChild(h);
  var inp=el('input');inp.placeholder='~/workspace/project';inp.value=shortPath(d.cwd||'');inp.setAttribute('aria-label',fmt('Path on {0}',d.host?(hostOf(d.host)||{}).name:T('This Mac')));s.box.appendChild(inp);
  var sg=el('div','sg');s.box.appendChild(sg);s.box.appendChild(el('div','sn',fmt('Tab completes, Return confirms, Esc cancels. ~ is the home folder on {0}.',d.host?(hostOf(d.host)||{}).name:T('This Mac'))));
  var rows=[],sel=-1,seq=0,timer0=0;
  function draw(){sg.textContent='';rows.forEach(function(r,i){var e=el('div','sgr'+(i===sel?' sel':''));e.appendChild(svg('folder',11));e.appendChild(el('span',null,r));e.addEventListener('mousedown',function(ev){ev.preventDefault();inp.value=r;suggest();});sg.appendChild(e);});}
  function suggest(){clearTimeout(timer0);timer0=setTimeout(function(){var v=inp.value,slash=v.lastIndexOf('/'),dir=slash>=0?v.slice(0,slash+1)||'/':'~',prefix=slash>=0?v.slice(slash+1):v,n=++seq;
    var pane=(threads(P.tree()).filter(function(x){return (x.s.host||null)===(d.host||null);})[0]||{p:{}}).p.id||P.focusedPaneId();
    P.api('POST',{action:'listDirs',pane:pane,path:dir,prefix:prefix}).then(function(j){if(n!==seq)return;var base=dir.replace(/\/$/,'');
      rows=(j.dirs||[]).slice(0,8).map(function(x){return (base?base:'')+'/'+x+'/';});
      if(!rows.length){var q=v.toLowerCase();rows=threads(P.tree()).filter(function(x){return (x.s.host||null)===(d.host||null)&&x.p.path&&shortPath(x.p.path).toLowerCase().indexOf(q)>=0;}).map(function(x){return shortPath(x.p.path);}).filter(function(x,i,a){return a.indexOf(x)===i;}).slice(0,8);}
      sel=rows.length?0:-1;draw();}).catch(function(e){P.log('deck:dirs',e);});},120);}
  function ok(){var v=inp.value.trim().replace(/\/+$/,'')||'~';s.close();d.cwd=v;d.folderOK=false;rerenderDraft(d);if(go)folderGate(d,go,function(){});}
  inp.addEventListener('input',suggest);
  inp.addEventListener('keydown',function(e){e.stopPropagation();if(e.isComposing)return;
    if(e.key==='Tab'){e.preventDefault();var r=rows[sel>=0?sel:0];if(r){inp.value=r;suggest();}}
    else if(e.key==='ArrowDown'||e.key==='ArrowUp'){e.preventDefault();if(rows.length){sel=(sel+(e.key==='ArrowDown'?1:-1)+rows.length)%rows.length;draw();}}
    else if(e.key==='Enter'){e.preventDefault();ok();}else if(e.key==='Escape'){e.preventDefault();s.close();}});
  var row=el('div','sb');row.appendChild(sbtn('Cancel',false,s.close));row.appendChild(sbtn('OK',true,ok));s.box.appendChild(row);
  setTimeout(function(){inp.focus();inp.select();suggest();},0);
}

// ── The side panel (DeckInspectorView, ⌘D): Changes, Files and Preview of the thread's folder ──
var UI_CSS3=[
'.dw-insp{flex:0 0 auto;width:var(--d-iw,436px);display:flex;flex-direction:column;min-width:0;background:#F8F9FB;border-left:1px solid var(--d-border);position:relative}',
'html[data-appearance="dark"] .dw-insp{background:#0E0F11}.dw-insp[hidden]{display:none}',
'.dw-irsz{position:absolute;left:-3px;top:0;bottom:0;width:6px;cursor:col-resize;z-index:2;touch-action:none}',
'.dw-itabs{flex:0 0 44px;display:flex;align-items:center;gap:6px;padding:7px 8px 0;box-sizing:border-box;border-bottom:1px solid var(--d-border)}',
'.dw-seg{display:flex;gap:2px;padding:2px;border-radius:8px;background:var(--d-pill)}.dw-seg button{display:inline-flex;align-items:center;gap:5px;height:24px;padding:0 9px;border:0;border-radius:6px;background:none;color:var(--d-fg2);font:600 12px/1 var(--d-font)}',
'.dw-seg button.on{background:var(--d-raised);box-shadow:inset 0 0 0 1px var(--d-border);color:var(--d-fg)}.dw-seg .cnt{padding:1px 5px;border-radius:6px;background:var(--d-pill);font:500 10.5px/1.2 var(--d-mono)}',
'.dw-itools{margin-left:auto;display:flex}.dw-itools button{width:26px;height:26px;padding:0;border:0;border-radius:6px;background:none;color:var(--d-fg3);display:inline-flex;align-items:center;justify-content:center}.dw-itools button:hover{background:var(--d-hover);color:var(--d-fg2)}',
'.dw-ibody{flex:1;overflow:auto;min-height:0}',
'.dw-ifilter{display:flex;align-items:center;gap:6px;margin:8px;padding:5px 8px;border-radius:7px;background:var(--d-pill);color:var(--d-fg3);font-size:11.5px}.dw-ifilter input{flex:1;min-width:0;border:0;outline:0;background:none;color:var(--d-fg);font:12px var(--d-font)}',
'.dw-iempty{padding:28px 16px;text-align:center;color:var(--d-fg3);font-size:12px}.dw-iempty.big{display:flex;flex-direction:column;align-items:center;gap:6px;padding-top:30vh}.dw-iempty.big b{color:var(--d-fg);font:600 12.5px/1.3 var(--d-font)}.dw-iempty.big span{max-width:240px;line-height:1.45;font-size:11px}.dw-iempty.big svg{color:var(--d-fg3);margin-bottom:4px}.dw-iempty.big .dw-gbtn{margin-top:8px}',
'.dw-file{margin:0 8px 8px;border:1px solid var(--d-border);border-radius:8px;overflow:hidden;background:var(--d-code)}',
'.dw-fhead{display:flex;align-items:center;gap:6px;height:30px;padding:0 8px;background:var(--d-codeh);font:12px var(--d-mono);color:var(--d-fg);cursor:default}',
'.dw-fhead .fn{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;direction:rtl;text-align:left}.dw-fhead .st{font:600 10px var(--d-mono);color:var(--d-amber)}.dw-fhead .st.A,.dw-fhead .st.U{color:var(--d-green)}.dw-fhead .st.D{color:var(--d-red)}',
'.dw-fhead .ad{color:var(--d-green)}.dw-fhead .de{color:var(--d-red)}.dw-fhead .fa{display:none;gap:2px}.dw-fhead:hover .fa{display:inline-flex}.dw-fhead .fa button{width:20px;height:20px;padding:0;border:0;border-radius:5px;background:none;color:var(--d-fg3);display:inline-flex;align-items:center;justify-content:center}.dw-fhead .fa button:hover{background:var(--d-hover)}',
'.dw-diff{margin:0;font:11.5px/1.5 var(--d-mono);white-space:pre;overflow-x:auto}.dw-insp.wrap .dw-diff{white-space:pre-wrap;overflow-wrap:anywhere}',
'.dw-diff div{padding:0 8px;min-height:17px}.dw-diff .a{background:color-mix(in srgb,#16A34A 9%,transparent)}.dw-diff .d{background:color-mix(in srgb,#DC2626 9%,transparent)}.dw-diff .h{background:color-mix(in srgb,var(--d-accent) 7%,transparent);color:var(--d-accent)}',
'.dw-crumb{display:flex;align-items:center;gap:4px;padding:8px 10px 0;color:var(--d-fg2);font:12px var(--d-mono)}.dw-crumb button{width:22px;height:22px;padding:0;border:0;border-radius:5px;background:none;color:var(--d-fg3);display:inline-flex;align-items:center;justify-content:center}',
'.dw-ent{display:flex;align-items:center;gap:7px;height:26px;margin:0 6px;padding:0 8px;border-radius:6px;color:var(--d-fg);font-size:12.5px}.dw-ent:hover{background:var(--d-hover)}.dw-ent svg{color:var(--d-fg3)}.dw-ent.dir svg{color:var(--d-accent)}',
'.dw-pv{display:flex;flex-direction:column;height:100%}.dw-pvh{display:flex;align-items:center;gap:6px;padding:6px 8px;border-bottom:1px solid var(--d-border);font:12px var(--d-mono);color:var(--d-fg2)}.dw-pvh span{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}',
'.dw-pvh button{width:24px;height:24px;padding:0;border:0;border-radius:5px;background:none;color:var(--d-fg3);display:inline-flex;align-items:center;justify-content:center}.dw-pvh button:hover{background:var(--d-hover)}',
'.dw-pv pre{flex:1;margin:0;padding:10px 12px;overflow:auto;font:11.5px/1.5 var(--d-mono);color:var(--d-fg)}.dw-pv img{max-width:100%;margin:12px auto;display:block}.dw-pv iframe{flex:1;border:0;background:#fff}'
];
var insp={tab:'changes',path:'',preview:null,data:{},q:'',wrap:false,width:LS.get('fugue.deck.inspectorWidth',436),open:LS.get('fugue.deck.inspector',true)};
function inspOpen(){return (ui.phone?insp.phoneOpen:insp.open)&&!!threadOf(cur);}
function toggleInspector(){setInsp(!(ui.phone?insp.phoneOpen:insp.open));}
function openInsp(){if(ui.phone)insp.phoneOpen=true;else{insp.open=true;LS.set('fugue.deck.inspector',true);}}
function openPreview(url){openInsp();insp.preview={url:url};insp.tab='preview';renderInspector(true);headEl._k=null;renderHead();}
function renderInspector(force){
  if(!inspEl)return;var show=inspOpen();inspEl.hidden=!show;if(!show)return;
  if(!inspEl._css){var st=el('style');st.textContent=UI_CSS3.join('\n');document.head.appendChild(st);inspEl._css=1;
    var rs=el('div','dw-irsz');inspEl.appendChild(rs);rs.addEventListener('pointerdown',function(e){var w0=insp.width;
      dragEdge(e,function(dx){insp.width=Math.max(310,Math.min(640,w0-dx));root.style.setProperty('--d-iw',insp.width+'px');},function(){LS.set('fugue.deck.inspectorWidth',insp.width);});});}
  root.style.setProperty('--d-iw',insp.width+'px');
  var k=cur+'|'+insp.tab+'|'+insp.path+'|'+JSON.stringify(insp.preview)+'|'+insp.wrap;
  if(!force&&inspEl._k===k)return;inspEl._k=k;
  while(inspEl.childNodes.length>1)inspEl.removeChild(inspEl.lastChild);
  if(ui.phone)inspEl.appendChild(phoneInspectorHead());
  var tabs=el('div','dw-itabs'),seg=el('div','dw-seg'),g=insp.data[cur]&&insp.data[cur].git;
  [['changes','Changes'],['files','Files']].concat(insp.preview?[['preview','Preview']]:[]).forEach(function(tb){
    var b=el('button',insp.tab===tb[0]?'on':'');b.type='button';b.appendChild(el('span',null,T(tb[1])));
    if(tb[0]==='changes'&&g&&g.files&&g.files.length){var a=0,r=0;g.files.forEach(function(f){a+=f.added||0;r+=f.removed||0;});b.appendChild(el('span','cnt',a||r?'+'+a+' −'+r:String(g.files.length)));}
    b.addEventListener('click',function(){insp.tab=tb[0];renderInspector(true);});seg.appendChild(b);});
  tabs.appendChild(seg);
  var tools=el('div','dw-itools');
  if(insp.tab==='changes'&&g&&g.files&&g.files.length){
    var fo=el('button');fo.type='button';fo.appendChild(svg(insp.folded?'down':'up',11));setTip(fo,insp.folded?'Expand All Diffs':'Collapse All Diffs');fo.addEventListener('click',function(){insp.folded=!insp.folded;insp.open1={};renderInspector(true);});tools.appendChild(fo);
    var wr=el('button');wr.type='button';wr.appendChild(svg('textquote',11));setTip(wr,insp.wrap?'Switch to Horizontal Scrolling':'Switch to Line Wrapping');wr.addEventListener('click',function(){insp.wrap=!insp.wrap;inspEl.classList.toggle('wrap',insp.wrap);renderInspector(true);});tools.appendChild(wr);
  }
  var rl=el('button');rl.type='button';rl.appendChild(svg('reload',11));setTip(rl,'Reload the Inspector');rl.addEventListener('click',inspReload);tools.appendChild(rl);
  tabs.appendChild(tools);inspEl.appendChild(tabs);
  var body=el('div','dw-ibody');inspEl.appendChild(body);
  if(insp.tab==='preview'&&insp.preview)return drawPreview(body);
  if(insp.tab==='files')return drawFiles(body);
  drawChanges(body);
}
function inspFetch(kind,body,cb){
  var pane=cur,at=Date.now(),d=insp.data[pane]=insp.data[pane]||{asks:{}},key=kind+'|'+(body.path||'');
  if(d[key]){cb(d[key]);return;}
  // Drawn again while it is read (another tab of the panel and back): the same read.
  (d.asks[key]=d.asks[key]||P.api('POST',Object.assign({action:kind,pane:pane},body)))
    .then(function(j){delete d.asks[key];d[key]=j;if(kind==='deckGit')d.git=j;if(pane===cur&&inspOpen())cb(j);})
    .catch(function(e){
      delete d.asks[key];if(pane!==cur||!inspOpen())return;
      // Lost while the phone slept (inspOnReturn): read again, once.
      if(e&&e.message==='timeout'&&at<insp.back)return inspFetch(kind,body,cb);
      cb({error:G._wbWhy(e)});
    });
}
function inspReload(){delete insp.data[cur];renderInspector(true);}
// Why the panel has nothing to show, and a button to read it again.
function inspFailed(text){
  var e=el('div','dw-iempty big'),b=el('button','dw-gbtn sec',T('Try Again'));e.appendChild(svg('warn',22));e.appendChild(el('span',null,text));
  b.type='button';b.addEventListener('click',inspReload);e.appendChild(b);return e;
}
// Back at the page: what could not be read is read again (the folder may have been allowed since),
// and a preview whose page never came is asked for again.
function inspOnReturn(){
  if(!on||document.visibilityState==='hidden'||!inspOpen())return;insp.back=Date.now();
  if(inspEl.querySelector('.dw-iempty .dw-gbtn,iframe.loading'))inspReload();
}
document.addEventListener('visibilitychange',inspOnReturn);window.addEventListener('online',inspOnReturn);
function drawChanges(body){
  body.appendChild(el('div','dw-iempty',T('Loading…')));
  inspFetch('deckGit',{},function(g){
    body.textContent='';
    if(g.error)return body.appendChild(inspFailed(T('Could not read the changes')+': '+g.error));
    if(!g.repo)return body.appendChild(bigEmpty('doc',T('This folder is not a Git repository'),T('Switch to a repository folder and the changed files and their line diffs show here.')));
    if(!g.files.length)return body.appendChild(el('div','dw-iempty',fmt('Working tree clean · {0}',g.branch||'')));
    var fl=el('div','dw-ifilter'),inp=el('input');fl.appendChild(svg('search',11));inp.placeholder=T('Filter changed files…');inp.value=insp.q;fl.appendChild(inp);fl.appendChild(el('span',null,fmt('{0} changed files',g.files.length)));body.appendChild(fl);
    var list=el('div');body.appendChild(list);
    function draw(){
      list.textContent='';var q=insp.q.toLowerCase();insp.open1=insp.open1||{};
      g.files.filter(function(f){return !q||f.path.toLowerCase().indexOf(q)>=0;}).forEach(function(f){
        var card=el('div','dw-file'),h=el('div','dw-fhead'),open=insp.open1[f.path]!=null?insp.open1[f.path]:!insp.folded;
        h.appendChild(svg(open?'down':'right',9));h.appendChild(el('span','st '+f.status,f.status));h.appendChild(el('span','fn',f.path));
        if(f.added)h.appendChild(el('span','ad','+'+f.added));if(f.removed)h.appendChild(el('span','de','−'+f.removed));
        var fa=el('span','fa');[['at','Reference this file in the composer',function(){addRef(f.path,false);focusComposer();}],['doc','Preview the whole file',function(){insp.preview={file:f.path};insp.tab='preview';renderInspector(true);}],['copy','Copy path',function(){copy(f.path);toast(T('Path copied'));}]].forEach(function(b){
          var bt=el('button');bt.type='button';bt.appendChild(svg(b[0],11));setTip(bt,b[1]);bt.addEventListener('click',function(e){e.stopPropagation();b[2]();});fa.appendChild(bt);});
        h.appendChild(fa);h.addEventListener('click',function(){insp.open1[f.path]=!open;draw();});card.appendChild(h);
        if(open){
          if(f.binary)card.appendChild(el('div','dw-iempty',T('Binary file changed')));
          else{var pre=el('div','dw-diff'),lines=String(f.diff||'').split('\n'),max=insp.more&&insp.more[f.path]?lines.length:400;
            lines.slice(0,max).forEach(function(l){if(/^(diff |index |--- |\+\+\+ )/.test(l))return;pre.appendChild(el('div',l[0]==='+'?'a':l[0]==='-'?'d':l.slice(0,2)==='@@'?'h':'',l||' '));});
            card.appendChild(pre);
            if(lines.length>max){var more=el('button','dw-fold',fmt('Show the remaining {0} lines…',lines.length-max));more.type='button';more.addEventListener('click',function(){(insp.more=insp.more||{})[f.path]=1;draw();});card.appendChild(more);}}
        }
        list.appendChild(card);
      });
    }
    inp.addEventListener('input',function(){insp.q=inp.value;draw();});inp.addEventListener('keydown',function(e){e.stopPropagation();});
    draw();
  });
}
function bigEmpty(glyph,title,text){var e=el('div','dw-iempty big');e.appendChild(svg(glyph,22));e.appendChild(el('b',null,title));if(text)e.appendChild(el('span',null,text));return e;}
function drawFiles(body){
  var path=insp.path||'';body.appendChild(el('div','dw-iempty',T('Loading…')));
  inspFetch('deckFiles',{path:path},function(j){
    body.textContent='';
    var cr=el('div','dw-crumb');if(path){var bk=el('button');bk.type='button';bk.appendChild(svg('right',10));bk.firstChild.style.transform='scaleX(-1)';setTip(bk,'Back to the parent folder');
      bk.addEventListener('click',function(){insp.path=path.indexOf('/')>=0?path.slice(0,path.lastIndexOf('/')):'';renderInspector(true);});cr.appendChild(bk);}
    cr.appendChild(el('span',null,'./'+path));body.appendChild(cr);
    if(j.error)return body.appendChild(inspFailed(j.error));
    var fl=el('div','dw-ifilter'),inp=el('input');fl.appendChild(svg('search',11));inp.placeholder=T('Filter this folder…');fl.appendChild(inp);body.appendChild(fl);
    var list=el('div');body.appendChild(list);
    function draw(){
      list.textContent='';var q=inp.value.toLowerCase(),rows=(j.entries||[]).filter(function(x){return !q||x.name.toLowerCase().indexOf(q)>=0;});
      if(!rows.length)list.appendChild(el('div','dw-iempty',T((j.entries||[]).length?'No matching files':'This folder is empty')));
      rows.forEach(function(x){var r=el('div','dw-ent'+(x.dir?' dir':''));r.appendChild(svg(x.dir?'folder':'doc',11));r.appendChild(el('span',null,x.name));
        var rel=(path?path+'/':'')+x.name;r.addEventListener('click',function(){if(x.dir){insp.path=rel;renderInspector(true);}else{insp.preview={file:rel};insp.tab='preview';renderInspector(true);}});
        r.addEventListener('contextmenu',function(e){e.preventDefault();menu([{label:T('Reference this file in the composer'),run:function(){addRef(rel,!!x.dir);}},{label:T('Copy path'),run:function(){copy(rel);toast(T('Path copied'));}}],e.clientX,e.clientY);});
        list.appendChild(r);});
    }
    inp.addEventListener('input',draw);inp.addEventListener('keydown',function(e){e.stopPropagation();});draw();
  });
}
function drawPreview(body){
  var pv=insp.preview,box=el('div','dw-pv'),h=el('div','dw-pvh');box.appendChild(h);body.appendChild(box);
  h.appendChild(el('span',null,pv.url||pv.file));
  function btn(g,tip,fn){var b=el('button');b.type='button';b.appendChild(svg(g,11));setTip(b,tip);b.addEventListener('click',fn);h.appendChild(b);}
  var what=pvOrigin(pv);
  if(what){
    // On the preview origin: a frame of its own origin (no sandbox), a fresh ticket each time it is drawn.
    btn('safari','Open in Browser',function(){openOut(pv);});
    if(pv.file)btn('at','Reference this file in the composer',function(){addRef(pv.file,false);focusComposer();});
    btn('xmark','Close Preview',function(){insp.preview=null;insp.tab='changes';renderInspector(true);});
    var wait=el('div','dw-iempty',T('Loading…'));box.appendChild(wait);
    var pane=cur;
    pvAsk(what).then(function(j){
      if(pane!==cur||!box.isConnected)return;
      var fr=el('iframe','loading');fr.addEventListener('load',function(){fr.className='';});fr.src=j.url;fr.setAttribute('referrerpolicy','no-referrer');fr.setAttribute('allow','autoplay; fullscreen');fr.setAttribute('allowfullscreen','');wait.replaceWith(fr);
    }).catch(function(e){
      if(pane!==cur||!box.isConnected)return;
      // Not a page this link may ask for: the browser tries itself.
      if(pv.url&&/^(host|remote)$/.test(e&&e.message)){pv.direct=true;return renderInspector(true);}
      // Without the preview origin (an old relay): an HTML or SVG file shows its source as before.
      if(pv.file&&/\.(html?|xhtml|svg)$/i.test(pv.file)){var pre=el('pre',null,T('Loading…'));wait.replaceWith(pre);return drawFileText(pv,pre,btn);}
      wait.replaceWith(inspFailed(pvError(e)));
    });
    return;
  }
  if(pv.url){
    btn('safari','Open in Browser',function(){window.open(pv.url,'_blank','noopener');});
    btn('xmark','Close Preview',function(){insp.preview=null;insp.tab='changes';renderInspector(true);});
    var fr=el('iframe');fr.src=pv.url;fr.setAttribute('sandbox','allow-scripts allow-forms allow-popups allow-same-origin');fr.setAttribute('referrerpolicy','no-referrer');box.appendChild(fr);return;
  }
  btn('at','Reference this file in the composer',function(){addRef(pv.file,false);focusComposer();});
  btn('xmark','Close Preview',function(){insp.preview=null;insp.tab='changes';renderInspector(true);});
  var pre=el('pre',null,T('Loading…'));box.appendChild(pre);
  drawFileText(pv,pre,btn);
}
function drawFileText(pv,pre,btn){
  inspFetch('deckFile',{path:pv.file},function(j){
    if(j.error){pre.replaceWith(inspFailed(j.error));return;}
    if(j.image){var im=document.createElement('img');im.alt='';im.src='data:'+j.mime+';base64,'+j.image;pre.replaceWith(im);
      btn('copy','Copy Image',function(){toast(T('Copied'));});return;}
    pre.textContent=j.text+(j.truncated?'\n…':'');btn('copy','Copy File Contents',function(){copy(j.text);toast(T('Copied'));});
  });
}

// ── Deck mode on a phone (the page's phone layout, !P.isDesktopDocked()): one column and a stack of
// two screens, as a phone's messages app: the conversations (the sidebar's rows, by host and
// session) and one conversation (the same renderer, header, cards and composer). Long presses stand
// in for the desktop's right clicks and hover buttons, bottom sheets for its popovers, the page's
// phone action sheet (pmShow) for its menus. The keyboard: Deck keeps to the visual viewport. ──
var PHONE_CSS=[
'#deck.phone:not([hidden]){display:block}#deck.phone{z-index:90;overflow:hidden;bottom:auto;height:100%;font-size:15px;-webkit-tap-highlight-color:transparent;touch-action:manipulation}',
'#deck.phone button{touch-action:manipulation}',
'#deck.phone>.dw-side,#deck.phone>.dw-main{position:absolute;left:0;top:0;right:0;bottom:0;width:auto;border:0;background:var(--d-canvas);transition:transform .32s cubic-bezier(.2,.8,.2,1),visibility 0s linear 0s;will-change:transform}',
'#deck.phone.noside>.dw-side{display:flex}',
'#deck.phone:not(.on-thread)>.dw-main{transform:translate3d(100%,0,0);visibility:hidden;transition:transform .32s cubic-bezier(.2,.8,.2,1),visibility 0s linear .32s}',
'#deck.phone.on-thread>.dw-side{transform:translate3d(-28%,0,0);visibility:hidden;transition:transform .32s cubic-bezier(.2,.8,.2,1),visibility 0s linear .32s}',
'#deck.phone.dragging>.dw-side,#deck.phone.dragging>.dw-main{transition:none;visibility:visible}',
'#deck.phone.dp-still>.dw-side,#deck.phone.dp-still>.dw-main{transition:none}',
// The transcript keeps its own visibility while its screen is hidden. `visibility` is inherited,
// so hiding .dw-main at the end of the slide back restyled every node of the conversation, and
// WebKit does that in full (Blink takes a shortcut): about 140 ms for 54,000 nodes in the iOS
// Simulator, and seconds on a phone with a long conversation, during which the list took no
// input. The transcript is off screen then (translated out of #deck, which clips) and aria-hidden
// with its screen; the header and the composer still go hidden (no focus, no keyboard).
'#deck.phone>.dw-main .dw-scroll{visibility:visible}',
// A long turn's segments (runs of steps, texts) are laid out only near the view, each on its own:
// the turn alone is one content-visibility unit, and a working agent's turn of hundreds of steps
// (a megabyte of transcript) was laid out whole while any of it showed. Sliding the screen that
// held it then took the main thread for 0.4-0.6 s in Safari on the iOS Simulator (seconds on the
// phone): the list took no input and the half-slid screen could show again after the slide.
'#deck.phone .dw-asst>.dw-work,#deck.phone .dw-asst>.dw-md,#deck.phone .dw-asst>.dw-remark{content-visibility:auto;contain-intrinsic-size:auto 120px}',
'#deck.phone .dw-asst>.dw-near{content-visibility:visible}',
'#deck:not(.phone) .dp-edge{display:none}',
'#deck.phone>.dw-main{box-shadow:-1px 0 0 var(--d-border),-12px 0 28px rgba(0,0,0,.08)}',
'#deck.phone .dw-band,#deck.phone .dw-sfoot,#deck.phone .dw-rsz,#deck.phone .dw-chrome,#deck.phone .dw-x,#deck.phone .dw-tip{display:none!important}',
'@media (prefers-reduced-motion:reduce){#deck.phone>.dw-side,#deck.phone>.dw-main,#deck .dp-sheet,#deck .dp-scrim{transition:none!important}}',
// Screen A (Terminal | Agents, ⋯; search and Activity; the rows; New Conversation) is Terminal
// mode's list as well: its styles and nodes are index.html's (_wbList).
'#deck.phone .dw-list{margin-bottom:0;padding:0 0 calc(96px + env(safe-area-inset-bottom));overscroll-behavior:contain;-webkit-overflow-scrolling:touch}',
'#deck.phone .dw-row.draft{height:64px;gap:12px}#deck.phone .dw-row.draft .dw-tile{flex:0 0 36px;transform:scale(1.6);transform-origin:center}#deck.phone .dw-row.draft .dw-cap{font-size:16px;opacity:1}',
// Screen B: the header (back, tile, title over folder · branch, ⋯).
'#deck.phone .dw-head{flex:0 0 auto;height:auto;min-height:52px;gap:6px;padding:env(safe-area-inset-top) max(4px,env(safe-area-inset-right)) 0 max(2px,env(safe-area-inset-left));border-bottom:.5px solid var(--d-border);background:var(--d-canvas)}',
'.dp-back{display:inline-flex;align-items:center;justify-content:center;flex:0 0 40px;width:40px;height:44px;padding:0;border:0;background:none;color:var(--d-accent)}.dp-back svg{width:22px;height:22px}.dp-back svg *{stroke-width:1.5}',
'#deck.phone .dw-head .dw-hicon{width:28px;height:28px;flex:0 0 28px}#deck.phone .dw-head .dw-hicon.pend{border-radius:7px}',
'.dp-ht{flex:1;min-width:0;display:flex;flex-direction:column;gap:1px;padding:4px 0}.dp-ht b{font:600 16px/20px var(--d-font);color:var(--d-fg);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
'.dp-ht small{font:400 12px/15px var(--d-font);color:var(--d-fg3);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}',
// The conversation, narrow.
'#deck.phone .dw-col{gap:16px;padding:14px max(14px,env(safe-area-inset-right)) 18px max(14px,env(safe-area-inset-left));-webkit-user-select:none;user-select:none;-webkit-touch-callout:none}',
'#deck.phone .dw-md,#deck.phone .dw-bubble{font-size:15.5px;line-height:1.5;-webkit-user-select:none;user-select:none}#deck.phone .dw-md .h1{font-size:19px}#deck.phone .dw-md .h2{font-size:17px}',
// Images keep the browser's own long press (copy, save, share).
'#deck.phone .dw-fimg{--mw:100%;--mh:320px}#deck.phone .dw-img img,#dw-viewer img{-webkit-touch-callout:default}',
'#deck.phone .dw-user,#deck.phone .dw-istrip.right{padding-left:36px}#deck.phone .dw-bubble{border-radius:18px;padding:9px 14px}',
'#deck.phone .dw-codeblock pre,#deck.phone .dw-out,#deck.phone .dw-shell>pre,#deck.phone .dw-shell>div{font-size:12.5px}#deck.phone .dw-codeblock pre{-webkit-overflow-scrolling:touch}',
'#deck.phone .dw-table{-webkit-overflow-scrolling:touch}#deck.phone .dw-table td,#deck.phone .dw-table th{white-space:nowrap;max-width:70vw;overflow:hidden;text-overflow:ellipsis}',
'#deck.phone .dw-sh{min-height:26px;font-size:13.5px}#deck.phone .dw-work{gap:2px}#deck.phone .dw-fold,#deck.phone .dw-dfoot{min-height:34px}#deck.phone .dw-earlier{height:36px;font-size:14px}',
'#deck.phone .dw-under .who{opacity:1}#deck.phone .dw-act{display:none!important}',
'#deck.phone .dw-turn.dp-press{border-radius:12px;background:var(--d-hover)}',
'#deck.phone .dw-col>.dw-end{position:sticky;bottom:0;z-index:2;margin:0 -14px;padding:4px 14px 8px;background:var(--d-canvas)}',
'#deck.phone .dw-col>.dw-end::before{content:"";position:absolute;left:0;right:0;bottom:100%;height:14px;background:linear-gradient(to bottom,color-mix(in srgb,var(--d-canvas) 0%,transparent),var(--d-canvas));pointer-events:none}',
// The background work's heading (foldHead): 44 px to tap, clear of the button to the end at its right.
// Folded, the parts of both its lines are one row: the words of the count give way first, then the
// state; the time and the number stay.
'#deck .dw-fd{display:flex;flex-direction:column;justify-content:center;width:100%;min-height:44px;padding:0 48px 0 0;border:0;border-radius:8px;background:none;color:inherit;text-align:left}#deck .dw-fd:active{background:var(--d-hover)}',
'#deck .dw-fd .st,#deck .dw-fd .dt,#deck .dw-fd .wd,#deck .dw-fd .num{display:none}#deck .dw-fd .hd .cv{flex:0 0 auto;width:9px;color:var(--d-fg3)}',
'#deck.phone .dw-end>.dw-bg{padding:0}#deck .dw-bg:not(.alongside) .dw-fd .lb{white-space:normal;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical}',
'#deck.phone .dw-col>.dw-end.folded{padding-top:0;padding-bottom:0}#deck .dw-end.folded .dw-bgr,#deck .dw-end.folded .more,#deck .dw-end.folded .dw-fd .lb,#deck .dw-end.folded .dw-live+.hd>svg:first-child{display:none}',
'#deck .dw-end.folded .dw-fd{flex-direction:row;align-items:center;justify-content:flex-start;padding-left:14px}#deck .dw-end.folded .dw-fd>*{display:contents}#deck .dw-end.folded .dw-fd>*>*{flex:0 0 auto;white-space:pre}',
'#deck .dw-end.folded .dw-live>span:not(.t),#deck .dw-end.folded .dw-fd .st{display:block;flex:0 1 auto;min-width:0;overflow:hidden;text-overflow:ellipsis;margin-left:7px}#deck .dw-end.folded .dw-fd .t{margin-left:7px}',
'#deck .dw-end.folded .dw-fd .dt,#deck .dw-end.folded .dw-fd .num{display:block}#deck .dw-end.folded .dw-fd .dt{margin:0 6px}#deck .dw-end.folded .dw-fd .wd{display:block;flex:0 99999 auto;min-width:0;overflow:hidden;text-overflow:ellipsis}',
'#deck .dw-end.folded .dw-fd .cv{margin-left:6px;transform:rotate(-90deg)}',
'#deck.phone .dw-jump{right:max(14px,env(safe-area-inset-right));bottom:14px;width:40px;height:40px}',
'#deck.phone .dw-empty,#deck.phone .dw-state0,#deck.phone .dw-fresh{margin-top:48px;padding:0 24px}',
// The composer: docked, safe-area and keyboard aware.
'#deck.phone .dw-foot{padding:6px max(10px,env(safe-area-inset-right)) calc(8px + env(safe-area-inset-bottom)) max(10px,env(safe-area-inset-left));gap:8px}',
'#deck.phone.kb .dw-foot{padding-bottom:8px}#deck.phone .dw-foot::before{top:-10px;height:10px}',
'#deck.phone .dw-comp textarea::placeholder{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}#deck.phone .dw-perm span{display:none}#deck.phone .dw-perm{width:36px;padding:0;justify-content:center}',
'#deck.phone .dw-comp{border-radius:20px}#deck.phone .dw-comp textarea{min-height:44px;padding:11px 14px 2px;font:16px/22px var(--d-font)}',
'#deck.phone .dw-bar{gap:4px;padding:0 6px 6px;flex-wrap:nowrap}#deck.phone .dw-ctl{height:36px;padding:0 8px;font-size:13.5px;border-radius:18px}#deck.phone .dw-ctl.plus{width:36px;flex:0 0 36px}',
'#deck.phone .dw-ctl .mt{max-width:30vw}#deck.phone .dw-ctx{display:none}',
// Send and Stop: Fugue Agents' 32 pt circle, as in the desktop layout; the touch target reaches 40 x 44.
'#deck.phone .dw-send{position:relative;width:32px;height:32px;flex:0 0 32px}#deck.phone .dw-send::after{content:"";position:absolute;inset:-6px -4px}',
'#deck.phone .dw-strip .cwd,#deck.phone .dw-strip .br,#deck.phone .dw-strip .hs{display:none}#deck.phone .dw-strip{min-height:0;font-size:12px}#deck.phone .dw-strip:empty{display:none}',
'#deck.phone .dw-chip{height:30px;font-size:12.5px}#deck.phone .dw-chip.img,#deck.phone .dw-chip.img img{height:64px}#deck.phone .dw-chip .rm{display:inline-flex;width:22px;height:22px;right:-7px;top:-7px}',
'#deck.phone .dw-chip:not(.img) .rm{width:22px;height:22px}#deck.phone .dw-quote button{width:32px;height:32px}',
'#deck.phone .dw-pop{max-height:min(300px,40vh);border-radius:14px}#deck.phone .dw-prow2{height:44px;font-size:14px}#deck.phone .dw-prow2 .nm,#deck.phone .dw-prow2 .tr{font-size:14px}',
'#deck.phone .dw-qact{gap:16px}#deck.phone .dw-qact button{padding:8px 0;font-size:13px}',
// The cards that ask, with big buttons.
'#deck.phone .dw-cards{max-height:52vh;overflow-y:auto;overscroll-behavior:contain}',
'#deck.phone .dw-gate{padding:14px 14px 14px 18px}#deck.phone .dw-gate .gm,#deck.phone .dw-gate .qq{font-size:15px}#deck.phone .dw-gate .gq{max-height:none}',
'#deck.phone .dw-opt{min-height:44px;padding:10px 12px}#deck.phone .dw-opt b{font-size:14.5px}#deck.phone .dw-opt small{font-size:12.5px}',
'#deck.phone .dw-gbtn{min-height:44px;padding:0 18px;font-size:15px;border-radius:12px}#deck.phone .dw-gbtn.sec{padding:0 14px}#deck.phone .dw-gate .gb.col .dw-gbtn{padding:12px 14px;text-align:left}',
'#deck.phone .dw-side-card .sc{max-height:min(300px,32vh)}#deck.phone.kb .dw-side-card .sc{max-height:min(300px,18vh)}#deck.phone .dw-side-card .sk textarea{height:42px;max-height:102px;padding:10px 12px;font-size:16px;line-height:20px}#deck.phone .dw-side-card .sk .dw-send{width:32px;height:32px;flex:0 0 32px;margin-bottom:5px}#deck.phone .dw-side-card .sh .x{position:relative}#deck.phone .dw-side-card .sh .x::after{content:"";position:absolute;inset:-11px}',
'#deck.phone .dw-gate input.ow{font-size:16px;padding:11px 12px}#deck.phone .dw-gate .gf{flex-wrap:wrap}',
'#deck.phone .dw-ask button{min-height:40px;padding:0 14px;font-size:14px}#deck.phone .dw-goal{font-size:14px}',
'#deck.phone .dw-handoff{flex-wrap:wrap;font-size:13px}#deck.phone .dw-handoff::before,#deck.phone .dw-handoff::after{display:none}#deck.phone .dw-handoff .cap{flex-wrap:wrap;padding:6px 12px}',
// A new conversation (the draft): host, session, folder and agent rows over the composer.
'#deck.phone .dw-main.draft .dw-hero{justify-content:flex-start;align-items:stretch;gap:14px;padding:22px max(16px,env(safe-area-inset-right)) 12px max(16px,env(safe-area-inset-left));overflow-y:auto}',
'.dp-new h2{margin:0 4px;font:700 24px/1.2 var(--d-font);letter-spacing:-.3px;color:var(--d-fg)}.dp-new p{margin:4px 4px 0;font-size:14px;color:var(--d-fg3)}',
'.dp-form{margin-top:16px;border-radius:14px;background:var(--d-card);box-shadow:inset 0 0 0 .5px var(--d-border);overflow:hidden}',
'.dp-fr{display:flex;align-items:center;gap:10px;width:100%;min-height:52px;padding:0 12px 0 14px;border:0;background:none;color:var(--d-fg);font:16px/1.2 var(--d-font);text-align:left;position:relative}',
'.dp-fr+.dp-fr::before{content:"";position:absolute;left:14px;right:0;top:0;height:.5px;background:var(--d-border)}.dp-fr:active{background:var(--d-hover)}',
'.dp-fr .l{flex:0 0 auto;color:var(--d-fg2)}.dp-fr .v{flex:1;min-width:0;display:flex;align-items:center;justify-content:flex-end;gap:6px;color:var(--d-fg);text-align:right}',
'.dp-fr .v span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.dp-fr .v img{width:22px;height:22px;flex:0 0 22px}.dp-fr>svg{flex:0 0 auto;color:var(--d-fg3)}.dp-fr:disabled .v{color:var(--d-fg3)}',
// Bottom sheets: a scrim, a grabber, dragged down to close.
'#deck .dp-scrim{position:absolute;inset:0;z-index:60;background:rgba(0,0,0,0);transition:background .25s}#deck .dp-scrim.show{background:rgba(0,0,0,.36)}',
'#deck .dp-sheet{position:absolute;left:0;right:0;bottom:0;display:flex;flex-direction:column;max-height:90%;border-radius:16px 16px 0 0;background:var(--d-raised);box-shadow:0 -6px 30px rgba(0,0,0,.2);transform:translate3d(0,100%,0);transition:transform .3s cubic-bezier(.2,.8,.2,1);padding-bottom:env(safe-area-inset-bottom)}',
'#deck .dp-scrim.show .dp-sheet{transform:none}#deck.kb .dp-sheet{padding-bottom:0}',
'.dp-grab{flex:0 0 22px;display:flex;justify-content:center;align-items:center;touch-action:none}.dp-grab::before{content:"";width:38px;height:5px;border-radius:3px;background:rgba(var(--d-fg-rgb),.2)}',
'.dp-sh{flex:0 0 auto;display:flex;align-items:center;gap:8px;min-height:40px;padding:0 8px 6px 18px;touch-action:none}.dp-sh b{flex:1;min-width:0;font:600 17px/1.2 var(--d-font);color:var(--d-fg)}',
'.dp-sh button{height:36px;padding:0 10px;border:0;background:none;color:var(--d-accent);font:600 16px/1 var(--d-font)}',
'.dp-text{flex:1;min-height:0;overflow:auto;margin:0;padding:4px 18px 18px;font:15px/1.55 var(--d-font);color:var(--d-fg);white-space:pre-wrap;overflow-wrap:anywhere;-webkit-user-select:text!important;user-select:text!important;-webkit-touch-callout:default}',
// The model picker as a sheet of a fixed height: agents in a row, models, then efforts and speeds
// as chips.
'#deck .dp-sheet.mp{height:min(86%,760px)}',
'#deck .dp-sheet .dw-mp{position:static;flex:1;min-height:0;width:auto;height:auto;border-radius:0;box-shadow:none;background:none}#deck .dp-sheet .dw-mp .mpm{flex-direction:column}',
'#deck .dp-sheet .dw-mp .rail{flex:0 0 auto;flex-direction:row;gap:6px;padding:4px 14px 10px;overflow-x:auto;border:0;background:none;scrollbar-width:none}',
'#deck .dp-sheet .dw-mp .rail button{flex:0 0 44px;width:44px;height:44px;border-radius:12px;background:var(--d-pill)}#deck .dp-sheet .dw-mp .rail button.on{background:var(--d-sel);box-shadow:inset 0 0 0 1.5px var(--d-accent)}',
'#deck .dp-sheet .dw-mp .rail button::before,#deck .dp-sheet .dw-mp .rail button::after{display:none}#deck .dp-sheet .dw-mp .rail img{width:28px;height:28px}#deck .dp-sheet .dw-mp .rail .sep{flex:0 0 1px;width:1px;height:28px;align-self:center;background:var(--d-border)}',
'#deck .dp-sheet .dw-mp .ml{flex:1 1 auto;min-height:120px;border:0;background:none}#deck .dp-sheet .dw-mp .ms{margin:0 14px;padding:0 10px;height:40px;border:0;border-radius:11px;background:var(--d-pill)}',
'#deck .dp-sheet .dw-mp .ms input{font-size:16px}#deck .dp-sheet .dw-mp .ms .rf{width:36px;height:36px}#deck .dp-sheet .dw-mp .mr{padding:6px 8px;-webkit-overflow-scrolling:touch}',
'#deck .dp-sheet .dw-mrow{height:48px;padding:0 10px;font-size:16px;border-radius:10px}#deck .dp-sheet .dw-mrow img{width:22px;height:22px}#deck .dp-sheet .dw-mrow .tg{font-size:12.5px}',
'#deck .dp-sheet .dw-mrow .st{display:inline-flex;align-items:center;justify-content:center;width:40px;height:40px;opacity:1}#deck .dp-sheet .dw-mrow .st svg{width:16px;height:16px}',
'#deck .dp-sheet .dw-mp .ef{flex:0 0 auto;min-height:96px;max-height:30%;overflow-y:auto;border-top:.5px solid var(--d-border)}#deck .dp-sheet .dw-mp .eh{padding:12px 18px 6px;font-size:12.5px}#deck .dp-sheet .dw-mrow .kb{display:none}',
'#deck .dp-sheet .dw-mp .mpb{flex:0 0 56px;padding:0 14px;border-top:.5px solid var(--d-border)}#deck .dp-sheet .dw-mp .spd{gap:6px;padding:0;background:none}',
'#deck .dp-sheet .dw-mp .spd button{height:38px;padding:0 14px;border-radius:19px;background:var(--d-pill);font-size:14px}#deck .dp-sheet .dw-mp .spd button.on{background:var(--d-accent-soft);color:var(--d-accent);box-shadow:none}',
'#deck .dp-sheet .dw-mp .er{display:flex;flex-wrap:wrap;gap:6px;padding:0 14px 10px}#deck .dp-sheet .dw-mp .er .dw-mrow{height:38px;padding:0 14px;border-radius:19px;background:var(--d-pill)}#deck .dp-sheet .dw-mp .er .dw-mrow.on{background:var(--d-accent-soft);color:var(--d-accent)}',
'#deck .dp-sheet .dw-mp .en{padding:4px 18px 12px;font-size:13px}',
// The side panel as a full screen over the conversation; the folder sheets and a subagent's conversation.
'#deck.phone>.dw-insp{position:absolute;inset:0;z-index:30;width:auto;border:0;padding-top:env(safe-area-inset-top);animation:dp-in .28s cubic-bezier(.2,.8,.2,1)}',
'@keyframes dp-in{from{transform:translate3d(0,100%,0)}}#deck.phone .dw-irsz{display:none}',
'.dp-ihead{display:flex;align-items:center;gap:6px;height:48px;padding:0 6px 0 16px}.dp-ihead b{flex:1;font:600 17px/1 var(--d-font);color:var(--d-fg)}.dp-ihead button{height:40px;padding:0 10px;border:0;background:none;color:var(--d-accent);font:600 16px/1 var(--d-font)}',
'#deck.phone .dw-itabs{flex:0 0 auto;height:auto;padding:0 8px 8px}#deck.phone .dw-seg button{height:32px;padding:0 12px;font-size:14px}#deck.phone .dw-itools button{width:40px;height:40px}',
'#deck.phone .dw-ibody{-webkit-overflow-scrolling:touch;padding-bottom:env(safe-area-inset-bottom)}#deck.phone .dw-fhead{height:44px;font-size:13px}#deck.phone .dw-fhead .fa{display:inline-flex}#deck.phone .dw-fhead .fa button{width:34px;height:34px}',
'#deck.phone .dw-ent{height:44px;font-size:15px}#deck.phone .dw-ifilter{padding:8px 10px}#deck.phone .dw-ifilter input{font-size:16px}#deck.phone .dw-crumb button{width:36px;height:36px}',
'#deck.phone .dw-diff{font-size:12px;-webkit-overflow-scrolling:touch}#deck.phone .dw-pv pre{font-size:12.5px}#deck.phone .dw-pvh button{width:38px;height:38px}',
'#deck.phone .dw-sheet-scrim{align-items:flex-end;padding:0;z-index:60}#deck.phone .dw-sheet-scrim>.dw-sheet{width:100%;border-radius:16px 16px 0 0;padding:20px max(16px,env(safe-area-inset-right)) calc(16px + env(safe-area-inset-bottom)) max(16px,env(safe-area-inset-left))}',
'#deck.phone .dw-sheet-scrim>.dw-sheet{max-height:88%;overflow-y:auto;box-shadow:0 -6px 30px rgba(0,0,0,.2)}',
'#deck.phone .dw-sheet-scrim>.dw-sheet .sb{gap:10px;margin-top:16px}#deck.phone .dw-sheet-scrim>.dw-sheet input{box-sizing:border-box;width:100%;margin-top:12px}',
'#deck.phone.kb .dw-sheet-scrim>.dw-sheet{padding-bottom:12px}#deck.phone .dw-sheet-scrim input{font-size:16px;height:44px}#deck.phone .dw-sheet-scrim .sgr{min-height:40px;font-size:14px}#deck.phone .dw-sheet-scrim .dw-gbtn{flex:1}',
'#deck.phone>.dw-sheet{padding:0;background:var(--d-canvas)}#deck.phone>.dw-sheet>div{width:100%;height:100%;min-height:0;border:0;border-radius:0;box-shadow:none;padding-top:env(safe-area-inset-top)}',
'#deck.phone>.dw-sheet .sc>div{padding:14px 14px calc(24px + env(safe-area-inset-bottom))}#deck.phone>.dw-sheet .x{flex:0 0 36px;width:36px;height:36px}#deck.phone>.dw-sheet .msg{margin-left:36px;font-size:15px}',
'#dw-viewer{z-index:95;touch-action:none}',
'#deck.phone .dw-toast{bottom:calc(90px + env(safe-area-inset-bottom));max-width:calc(100% - 32px);font-size:14px}',
'#deck.phone .dw-pscrim{display:none}'
];
// Glyphs the phone adds: a back chevron, a camera.
GLYPH.back='<path d="M7.8 1.8L3.6 6l4.2 4.2"/>';
GLYPH.camera='<path d="M1.4 4.2a1 1 0 0 1 1-1h1.6l1-1.4h2l1 1.4h1.6a1 1 0 0 1 1 1v5a1 1 0 0 1-1 1H2.4a1 1 0 0 1-1-1z"/><circle cx="6" cy="6.6" r="1.9"/>';
var ph={screen:'list',pushed:false,pushSeq:0,vh:0,vt:0,searchEl:null,actBtn:null,actDot:null,fab:null,edge:null,raf:0};
// The phone's layout follows the page's: a window made desktop-size shows the desktop's Deck (the
// thread on screen kept), and back.
function phoneSync(entering){
  var want=!P.isDesktopDocked();if(want===ui.phone&&!entering)return;
  ui.phone=want;root.classList.toggle('phone',want);
  if(want){
    // Coming from the desktop layout the thread stays on screen; a fresh Deck starts at the list.
    ph.screen=entering||!cur?'list':'thread';closePalette();tipHide();
    if(ph.screen==='thread'&&pendingTab(cur)==null&&!threadOf(cur))ph.screen='list';
  }else{
    if(ph.pushed){ph.pushed=false;try{history.back();}catch(_e){P.log('deck:history',_e);}}
    root.style.height=root.style.top='';root.classList.remove('kb','on-thread','dragging');ph.vh=ph.vt=0;
    if(ph.sheet)ph.sheet.close();
  }
  applyScreen();phoneViewport();
  lastSideKey='';lastConvKey='';headEl._k=null;footEl._k=null;heroHead._k=null;
  if(comp.picker)closePicker();
  renderSide();renderHead();renderBody();renderInspector(true);autosize();syncPhoneTop();
}
function applyScreen(){
  if(!root)return;var t=ui.phone&&ph.screen==='thread';root.classList.toggle('on-thread',t);
  if(ui.phone){sideEl.setAttribute('aria-hidden',t?'true':'false');mainEl.setAttribute('aria-hidden',t?'false':'true');}
  else{sideEl.removeAttribute('aria-hidden');mainEl.removeAttribute('aria-hidden');}
}
// Screen A ⇄ screen B. The thread screen is a history entry, so the browser's back (and iOS's edge
// swipe) comes back to the list.
function phShow(screen,fromHistory){
  if(!ui.phone||ph.screen===screen&&!fromHistory)return;
  ph.screen=screen;
  if(screen==='thread'){
    // The conversation is drawn before its screen slides in and before its history entry is
    // pushed (pushThread), at its latest (the user's choice, 2026-12-21), however it was left.
    lastConvKey='';C.holdEnd();C.quiet(420);renderBody();if(cur&&!pendingTab(cur)){fetchNow();markSeen(cur);}
    if(ph.pushed||fromHistory)applyScreen();else pushThread();
  }else{
    applyScreen();ph.pushSeq++;
    if(ph.pushed&&!fromHistory){ph.pushed=false;try{history.back();}catch(_e){P.log('deck:history',_e);}}
    if(fromHistory)ph.pushed=false;
    if(document.activeElement&&root.contains(document.activeElement))document.activeElement.blur();
    closePop();if(comp.picker)closePicker();if(insp.phoneOpen){insp.phoneOpen=false;renderInspector(true);}
    lastSideKey='';renderSide();
  }
}
// The thread screen's history entry, pushed once a frame showing the list has been drawn with the
// conversation being opened already in the page (the list's screen slides away at the same time).
// iOS Safari's swipe back covers the page with the picture it took of the list when this entry was
// pushed, and takes it away only once the page's render tree is at least half the size it had then
// (WebKit's ViewGestureController: RenderTreeSizeThreshold), else after a 3 s watchdog. Pushed at
// once, that size still counted the conversation left before (kept in the page, off screen): back
// from a short conversation opened after a long one, the stale picture of the list stayed 2.5 s
// after the swipe, taps going to the page under it (user report 2026-12-20, build 857; reproduced
// with WebKit's testing back swipe on the iOS 26.3 Simulator, its ViewGestures log naming the
// threshold). Two frames: the first lays the conversation out, the second runs once the browser
// has that frame (its render tree size with it).
function pushThread(){
  var my=++ph.pushSeq;
  function go(){
    if(my!==ph.pushSeq||!on||!ui.phone||ph.screen!=='thread'||ph.pushed)return;
    applyScreen();try{history.pushState({fugueDeck:'thread'},'');ph.pushed=true;}catch(_e){P.log('deck:history',_e);}
    dgPushed();
  }
  if(document.visibilityState==='hidden'){go();return;}
  requestAnimationFrame(function(){requestAnimationFrame(go);});
}
function phOpen(pane){
  if(pane!==cur)select(pane);else{lastConvKey='';renderBody();}
  phShow('thread');
}
function phBack(){if(ui.phone)phShow('list');}
// The visual viewport: with the on-screen keyboard up Deck takes only what shows, so the composer
// sits on the keyboard; the conversation keeps its distance from the end (at the end, stays there).
function phoneViewport(){
  ph.raf=0;if(!on||!ui.phone||!root)return;var vv=window.visualViewport;if(!vv)return;
  var h=Math.round(vv.height),top=Math.max(0,Math.round(vv.offsetTop));
  if(h===ph.vh&&top===ph.vt)return;
  ph.vh=h;ph.vt=top;root.style.height=h+'px';root.style.top=top+'px';
  root.classList.toggle('kb',window.innerHeight-h-top>80);
  // The rows' places are those over the keyboard from here on (the conversation keeps its distance
  // from its end by itself).
  C.mark();autosize();
}
function phoneViewportSoon(){if(!ph.raf)ph.raf=requestAnimationFrame(phoneViewport);}
// A long press (a right click with a mouse) on a node matching `sel` inside `box`: fn(node). The
// click a press ends with is swallowed; a move of 10 px is a scroll, not a press.
function holdOn(box,sel,fn){G._wbList.holdOn(box,sel,fn,function(){return ui.phone;});}
// A bottom sheet over Deck: a grabber and an optional title row; dragged down (or a tap on the
// scrim) closes it. {box, body, close}.
function bottomSheet(title,onClose,action){
  if(ph.sheet)ph.sheet.close();
  var scrim=el('div','dp-scrim'),box=el('div','dp-sheet'),grab=el('div','dp-grab'),head=null,closed=false;box.appendChild(grab);
  if(title!=null){head=el('div','dp-sh');head.appendChild(el('b',null,title));if(action)head.appendChild(action);var done=el('button',null,T('Done'));done.type='button';done.addEventListener('click',function(){api.close();});head.appendChild(done);box.appendChild(head);}
  scrim.appendChild(box);root.appendChild(scrim);void scrim.offsetWidth;scrim.classList.add('show');
  var api={box:box,close:function(){if(closed)return;closed=true;if(ph.sheet===api)ph.sheet=null;scrim.classList.remove('show');setTimeout(function(){scrim.remove();},280);if(onClose)onClose();}};
  scrim.addEventListener('click',function(e){if(e.target===scrim)api.close();});
  [grab,head].forEach(function(h){if(!h)return;var y0=null,dy=0;
    h.addEventListener('touchstart',function(e){y0=e.touches[0].clientY;dy=0;box.style.transition='none';},{passive:true});
    h.addEventListener('touchmove',function(e){if(y0==null)return;dy=Math.max(0,e.touches[0].clientY-y0);box.style.transform='translate3d(0,'+dy+'px,0)';},{passive:true});
    h.addEventListener('touchend',function(){if(y0==null)return;y0=null;box.style.transition='';if(dy>Math.min(140,box.offsetHeight*.25))api.close();box.style.transform='';},{passive:true});});
  ph.sheet=api;return api;
}
// The text of a turn, selectable, in a sheet (the conversation itself is not, so a long press can
// offer this, copy and quote).
function textSheet(text){var s=bottomSheet(T('Select Text'));var pre=el('div','dp-text',text);s.box.appendChild(pre);s.box.style.height='80%';}
function turnMenu(node){
  var turn=node.closest('.dw-turn')||node,items=[];
  Array.prototype.forEach.call(turn.querySelectorAll(':scope>.dw-under .dw-act,:scope .dw-under .dw-act,:scope>div>.dw-act'),function(b){
    var label=(b.textContent||'').trim();if(!label||items.some(function(i){return i.label===label;}))return;
    items.push({label:label,run:function(){b.click();if(/^(Copy|复制)/.test(label))toast(T('Copied'));}});});
  var body=turn.querySelector('.dw-bubble,.dw-md')||turn,text=(body.innerText||body.textContent||'').trim();
  if(!items.some(function(i){return /^(Copy|复制)$/.test(i.label);})&&text)items.unshift({label:T('Copy'),run:function(){copy(text);toast(T('Copied'));}});
  if(text)items.push({label:T('Select Text'),run:function(){textSheet(text);}});
  if(items.length)menu(items,0,0);
}
function linkSheet(a){
  var path=a.getAttribute('data-deck-path'),href=a.getAttribute('data-deck-link')||a.getAttribute('href');
  if(path!=null)return menu([{label:T('Open'),run:function(){openPath(path);}},{label:T('Copy path'),run:function(){copy(path);toast(T('Path copied'));}}],0,0,path);
  if(!/^https?:/i.test(href))return;
  var items=[{label:T('Open in Browser'),run:function(){openOut({url:href});}},{label:T('Copy Link'),run:function(){copy(href);toast(T('Link copied'));}}];
  // The machine's own page: the viewer shows it from the preview origin.
  if(pvOrigin({url:href}))items.unshift({label:T('Open'),run:function(){openPreview(href);}});
  menu(items,0,0,href);
}
// Screen A's own bar: the mode switch (the one the terminal's title bar starts with, from
// index.html's _wbModeSeg), ⋯; the search field and Activity.
function buildPhone(){
  var st=el('style');st.id='deck-phone-css';st.textContent=PHONE_CSS.join('\n');document.head.appendChild(st);
  var W=G._wbList;
  ph.top=W.top({more:function(){menu(phListMenu(),0,0);},search:function(v){ui.filter=v;lastSideKey='';renderSide();},
    activity:function(){ui.activity=!ui.activity;LS.set('fugue.deck.activity',ui.activity);applySide();syncPhoneTop();lastSideKey='';renderSide();listEl.scrollTop=0;}});
  ph.searchEl=ph.top.input;ph.actBtn=ph.top.act;ph.actDot=ph.top.dot;sideEl.insertBefore(ph.top.el,listEl);
  ph.fab=W.fab(T('New Conversation'),function(){newDraft();});sideEl.appendChild(ph.fab);
  // Long presses: a row, a session or host header (their menus); a turn; a link.
  holdOn(listEl,'.dw-row,.dw-ghead,.dw-host,.dw-agroup',function(n,x,y){sideMenu({target:n,clientX:x,clientY:y,preventDefault:function(){}});});
  holdOn(colEl,'a[href],a[data-deck-path],.dw-turn',function(n){if(n.matches('a'))linkSheet(n);else turnMenu(n);});
  // The edge swipe back (the browser's own, on iOS, goes back through history the same way).
  // In an iOS browser tab (navigator.standalone false: Safari, or another WebKit browser) the browser
  // has its own edge swipe back, through the history entry the thread screen is: the strip is not
  // put there. It and WebKit's swipe both took the same touch: the page dragged its two screens under
  // WebKit's moving picture of the list (two lists over each other), and at release the page's
  // history.back() made WebKit cancel its own back and spring the page back while the page switched
  // (harness app on the iOS Simulator, user report 2026-12-20). A home-screen web app has no
  // browser swipe and keeps the strip, as do other platforms.
  ph.edge=el('div','dp-edge');ph.edge.style.cssText='position:absolute;left:0;top:0;bottom:0;width:18px;z-index:9;touch-action:none';
  if(navigator.standalone===false)ph.edge.style.display='none';
  mainEl.appendChild(ph.edge);
  var sx=0,st0=0,dx=0;
  ph.edge.addEventListener('touchstart',function(e){if(!ui.phone||ph.screen!=='thread')return;sx=e.touches[0].clientX;st0=Date.now();dx=0;root.classList.add('dragging');},{passive:true});
  ph.edge.addEventListener('touchmove',function(e){if(!root.classList.contains('dragging'))return;dx=Math.max(0,e.touches[0].clientX-sx);var w=root.clientWidth||1;
    mainEl.style.transform='translate3d('+dx+'px,0,0)';sideEl.style.transform='translate3d('+(-28+28*dx/w)+'%,0,0)';},{passive:true});
  function dragOff(){root.classList.remove('dragging');mainEl.style.transform=sideEl.style.transform='';}
  // A touch the browser took (touchcancel) only puts the screens back: going back is the browser's
  // then, and the page's own history.back() on top of it went back twice.
  function end(e){if(!root.classList.contains('dragging'))return;var w=root.clientWidth||1,fast=dx/Math.max(1,Date.now()-st0)>.6;
    dragOff();if(e&&e.type==='touchcancel')return;if(ph.screen==='thread'&&(dx>w*.33||fast&&dx>40))phBack();}
  ph.edge.addEventListener('touchend',end,{passive:true});ph.edge.addEventListener('touchcancel',end,{passive:true});
  // The browser's own back (iOS Safari's edge swipe draws its own slide over the page): the list at
  // once, without the page's slide under it, which showed half done when Safari's picture went.
  window.addEventListener('popstate',function(){
    // Back from an image shown large is to the conversation.
    if(on&&ui.phone&&ph.screen==='thread'&&C.closeViewer()){try{history.pushState({fugueDeck:'thread'},'');}catch(_e){P.log('deck:history',_e);}return;}
    if(on&&ui.phone&&ph.screen==='thread'){ph.pushed=false;dragOff();root.classList.add('dp-still');phShow('list',true);
    requestAnimationFrame(function(){requestAnimationFrame(function(){root.classList.remove('dp-still');});});}});
  if(window.visualViewport){window.visualViewport.addEventListener('resize',phoneViewportSoon);window.visualViewport.addEventListener('scroll',phoneViewportSoon);}
  // The send button keeps the keyboard up (the field keeps the focus), as a messages app does.
  sendBtn.addEventListener('mousedown',function(e){if(ui.phone&&document.activeElement===ta)e.preventDefault();});
}
function syncPhoneTop(){
  if(!ph.actBtn)return;ph.actBtn.classList.toggle('on',ui.activity);
  if(ph.searchEl&&ph.searchEl.value!==ui.filter)ph.top.set(ui.filter);
}
// ⋯ on the list: what the desktop's band, footer and background menu hold. Not the background
// menu's Rename/Close Session: the list has no current session (it would name the first one);
// a session's own header holds those.
function phListMenu(){
  var dark0=dark(),skip=[T('New Tab'),'renameSession','closeSession'];
  return [{label:T('New Conversation'),run:function(){newDraft();}}].concat(backgroundMenu().filter(function(it){return it==='-'||it&&skip.indexOf(it.label)<0&&skip.indexOf(it.id)<0;}))
    .concat(['-',{label:T(dark0?'Switch to Light Appearance':'Switch to Dark Appearance'),run:toggleAppearance},{label:T('Settings'),run:function(){if(G._wbOpenSettings)G._wbOpenSettings();}}]);
}
// A row of the list, as Terminal mode's list draws it.
function phRow(x){
  var p=x.p;
  return G._wbList.row({pane:p.id,icon:p.icon,title:x.title,since:p.since,unseen:p.unseen&&!(ph.screen==='thread'&&p.id===cur),state:p.working?'working':p.activity,
    pin:pinned(x)?sym('rowPin',1.2):null,note:G._wbList.where(p.path,x.s.host)||x.s.name||'',todos:p.todos});
}
// Screen B's header: back, the tile, the title over folder · branch, ⋯ (the thread's actions).
function phoneHead(th,d,s){
  var inf=info();
  var k=JSON.stringify(['ph',cur,th&&[th.title,th.p.icon,th.p.path,th.s.host],d&&[d.title,d.named,d.cwd,d.host],inf.branch,dark()]);
  if(headEl._k===k)return;headEl._k=k;headEl.textContent='';headEl.title='';
  var bk=el('button','dp-back');bk.type='button';bk.appendChild(svg('back',22));bk.setAttribute('aria-label',T('Back'));bk.addEventListener('click',phBack);headEl.appendChild(bk);
  var title,sub=[];
  if(th){title=th.title;var img=document.createElement('img');img.className='dw-hicon';img.alt='';img.src=tileURL(th.p.icon);headEl.appendChild(img);
    var hp=headPath(th.p.path,'',th.s.host);if(hp)sub.push(hp);if(inf.branch)sub.push(inf.branch);}
  else{title=d&&d.named?d.title:T('New Conversation');var pi=el('span','dw-hicon pend');pi.appendChild(svg('sparkles',13));headEl.appendChild(pi);if(d&&d.host)sub.push((hostOf(d.host)||{}).name||d.host);}
  var tt=el('div','dp-ht');tt.appendChild(el('b',null,title));if(sub.length)tt.appendChild(el('small',null,sub.join(' · ')));headEl.appendChild(tt);
  var more=el('button','dp-ib');more.type='button';more.appendChild(svg('ellipsis',20));more.setAttribute('aria-label',T('More'));more.addEventListener('click',function(){menu(phThreadMenu(),0,0,title);});headEl.appendChild(more);
}
function phThreadMenu(){
  var x=threadOf(cur),d=pendingTab(cur),t=cur&&S(cur).t;
  if(d)return [{label:T('Rename Tab…'),run:function(){var v=window.prompt(T('Tab name'),d.named?d.title:'');if(v!=null){v=v.trim();d.title=v||T('New Agent');d.named=!!v;rerenderDraft(d);}}},'-',{label:T('Close Tab'),danger:true,run:function(){dropDraft(d.id);}}];
  if(!x)return [{label:T('Settings'),run:function(){if(G._wbOpenSettings)G._wbOpenSettings();}}];
  var items=[{label:T('Model and Effort'),run:function(){openPicker();}},{label:T('Changes and Files'),run:function(){setInsp(true);}},
    {label:T('Open in Terminal'),run:openInTerminal}];
  // The thread's id: the app-server's, else the log's own name (Claude Code's session id).
  var cid=t&&(t.conversation_id||String(t.source_path||'').replace(/^.*\//,'').replace(/\.jsonl?$/,''));
  if(cid)items.push({label:T('Copy Conversation ID'),run:function(){copy(cid);toast(T('Copied'));}});
  items.push('-');
  tabMenu(x).forEach(function(it){if(it&&it!=='-'&&it.label===T('Focus in Terminal'))return;
    if(it&&it!=='-'&&(it.label===T('Close Tab')||it.label===T('Close Pane')))it.danger=true;items.push(it);});
  items.push('-');items.push({label:T('Settings'),run:function(){if(G._wbOpenSettings)G._wbOpenSettings();}});
  return items;
}
// Open in Terminal: Terminal mode on the thread's tab, its own screen (not Terminal mode's tabs, where
// the mode switch lands); the thread's history entry becomes the tab screen's, so one back reaches a
// list there too (index.html's _wbTermOpen).
function openInTerminal(){
  var id=cur,hand=ph.pushed;ph.pushed=false;G._wbMode('terminal');
  if(G._wbTermOpen&&id)G._wbTermOpen(id,hand);
}
// A new conversation on a phone: where it runs (host, session, folder) and who (agent and model),
// each a row; the first message in the composer starts it.
function phoneHero(d){
  var host=d?d.host:null,s=d&&d.session&&sessionById(d.session),agent=d?d.agent:lastAgent();
  var k=JSON.stringify(['ph',d&&[d.id,d.cwd,d.host,d.session,d.sessionName,d.agent,d.model,d.modelLabel,d.effort],dark()]);if(heroHead._k===k)return;heroHead._k=k;heroHead.textContent='';
  var box=el('div','dp-new');box.appendChild(el('h2',null,T('What should we do in')+' '+(dirName(d&&d.cwd)||'~')+T('?')));box.appendChild(el('p',null,T('Type a task below; @ references files, / runs commands.')));
  var form=el('div','dp-form');
  function row(label,value,icon,fn,disabled){var b=el('button','dp-fr');b.type='button';b.disabled=!!disabled;b.appendChild(el('span','l',T(label)));var v=el('span','v');if(icon)v.appendChild(icon);v.appendChild(el('span',null,value));b.appendChild(v);b.appendChild(svg('right',11));
    b.addEventListener('click',function(e){fn(e.currentTarget.getBoundingClientRect());});form.appendChild(b);return b;}
  var hosts=(P.tree()||{}).hosts||[];
  if(hosts.length)row('Host',host?(hostOf(host)||{}).name||host:T('This Mac'),null,function(){menu(hostChoicesFor(d),0,0,T('Host'));});
  row('Session',s?s.name:fmt('{0} (new)',d&&d.sessionName||T('New Session')),null,function(){menu(sessionChoices(d),0,0,T('Session'));});
  row('Folder',shortPath(d&&d.cwd)||'~',null,function(r){folderMenu(d,r);});
  var im=document.createElement('img');im.alt='';im.src=tileURL(iconFor(agent));
  row('Agent',[agentTitle(agent,host),d&&d.modelLabel,d&&d.effort&&effortWord(d.effort)].filter(Boolean).join(' · '),im,function(){openPicker();});
  box.appendChild(form);heroHead.appendChild(box);
}
function sessionChoices(d){
  var ss=((P.tree()||{}).sessions||[]).filter(function(s){return (s.host||null)===(d.host||null);});
  return ss.map(function(s){return {label:s.name,checked:d.session===s.id,run:function(){d.session=s.id;d.cwd=cwdFor(s.id)||d.cwd;d.folderOK=false;rerenderDraft(d);}};})
    .concat(['-',{label:T('New Session'),checked:!d.session,run:function(){d.session=null;d.sessionName=d.sessionName||randomName();rerenderDraft(d);}}]);
}
// The side panel on a phone: its own open state (the desktop's is kept for the desktop).
function setInsp(v){if(ui.phone){insp.phoneOpen=v;if(v&&!insp.phoneSeen){insp.phoneSeen=1;insp.folded=true;}}else{insp.open=v;LS.set('fugue.deck.inspector',v);}renderInspector(true);headEl._k=null;renderHead();}
function phoneInspectorHead(){
  var h=el('div','dp-ihead');h.appendChild(el('b',null,T('Changes and Files')));var x=el('button',null,T('Done'));x.type='button';x.addEventListener('click',function(){setInsp(false);});h.appendChild(x);return h;
}

// ── One place in the two lists of a phone: Terminal mode's tabs, Agents mode's conversations ──
// The lists run in one order, and Agents mode's leaves out the tabs without an agent (and has the
// pins on top), so a switch goes by what is on screen, not by the scroll offset. The hosts, sessions
// and tabs both lists have are the fixed points, straight lines run between them, and what is at a
// third of the list's height keeps its height on screen:
// - a tab there that both have stays where it is, and so do the ones next to it;
// - in a run of plain terminals, the line falls between the two around it that both have, so
//   further down one list is never further up the other;
// - at the top it stays at the top;
// - back again without a scroll in between, the list is where it was left, so switching to and fro
//   does not creep.
// A list showing Activity against one showing its tabs has another order: each keeps its own place.
var placed=null;
function placesIn(sc){
  var o=sc.getBoundingClientRect().top,seen={},out=[];
  Array.prototype.forEach.call(sc.querySelectorAll('.dw-host,.dw-ghead[data-session],.dw-row[data-pane]'),function(n){
    if(n.closest('.dw-pins'))return;
    var pane=n.getAttribute('data-pane'),at=pane&&P.locateId(pane),b=n.getBoundingClientRect();
    var k=pane?at&&at.tab&&'t'+at.tab.id:n.classList.contains('dw-host')?'h'+n.getAttribute('data-host'):'s'+n.getAttribute('data-session');
    if(k&&b.height&&!seen[k]){seen[k]=1;out.push({k:k,y:b.top-o,h:b.height});}
  });
  return out;
}
function listPlace(from){
  var act=document.getElementById('nav-pact'),h=from.clientHeight;
  if(!h||!!(act&&act.classList.contains('on'))!==!!ui.activity)return null;
  return {from:from,top:from.scrollTop,h:h,at:placesIn(from)};
}
function placeList(was,to){
  if(!was||!to.clientHeight)return;
  var line=was.h/3,by={},top=to.scrollTop,y,own=was.at.filter(function(x){return x.y+x.h>0;})[0];
  placesIn(to).forEach(function(x){by[x.k]=x;});
  if(placed&&placed.to===was.from&&placed.from===to&&Math.abs(was.top-placed.set)<2){
    var o=placed.own&&by[placed.own.k];y=o?top+o.y-placed.own.y:placed.top;
  }else if(was.top<24)y=0;
  else{
    // The fixed points around the line: [its height in the list left, in the one shown].
    var lo=[-was.top,-top],hi=null;
    was.at.forEach(function(x){var t=by[x.k];if(t)[[x.y,t.y],[x.y+x.h,t.y+t.h]].forEach(function(p){
      if(p[1]<lo[1])return;if(p[0]<=line)lo=p;else if(!hi)hi=p;});});
    y=top+lo[1]-line+(hi?(hi[1]-lo[1])*(line-lo[0])/(hi[0]-lo[0]):line-lo[0]);
  }
  to.scrollTop=Math.max(0,y);
  placed={from:was.from,to:to,top:was.top,own:own,set:to.scrollTop};
}

// ── Showing and hiding: the switch (index.html's _wbMode) ──
function tick0(){if(!on)return;settleDrafts();renderSide();renderHead();if(!pendingTab(cur)){if(!convHidden()){fetchInfo(cur);fetchScreen(cur);}applySwitches();}renderInspector();}
function setMode(m){
  if(m==='deck'){
    build();
    if(!on){
      var tabsEl=document.getElementById('nav-panel'),was=P.isDesktopDocked()?null:listPlace(tabsEl);
      on=true;root.hidden=false;ui.phone=!P.isDesktopDocked();root.classList.toggle('phone',ui.phone);ph.screen='list';
      // The tab on screen, if an agent runs in it; else the one shown before, else the first.
      var th=threadOf(P.focusedPaneId());
      if(th)cur=th.p.id;else if(!cur||(!threadOf(cur)&&!pendingTab(cur))){var first=threads(P.tree())[0];cur=first?first.p.id:null;}
      ta.value=cur&&drafts[cur]||'';autosize();lastSideKey='';lastConvKey='';headEl._k=footEl._k=null;treeSeen=P.tree();
      phoneSync(true);if(ui.phone&&document.activeElement&&document.activeElement!==document.body&&!root.contains(document.activeElement))document.activeElement.blur();
      // The tick starts with no tab shown too: the page can be up before its tree is (a reload),
      // or before any agent runs, and the tabs are listed, and one shown, once they come.
      late=!cur;
      renderSide();renderHead();renderBody(true);renderInspector(true);fetchNow();if(cur&&!pendingTab(cur))fetchInfo(cur,true);
      placeList(was,listEl);
      focusComposer();
    }
    return;
  }
  if(!on)return;
  if(ph.pushed){ph.pushed=false;try{history.back();}catch(_e){P.log('deck:history',_e);}}if(ph.sheet)ph.sheet.close();if(document.activeElement&&root&&root.contains(document.activeElement))document.activeElement.blur();
  var left=ui.phone&&listPlace(listEl);
  on=false;clearTimeout(timer);timer=0;if(root)root.hidden=true;closePalette();closePicker();
  // Terminal mode shows the tab Deck showed.
  if(cur&&P.locateId(cur)&&window._wbShowPane)window._wbShowPane(cur);
  if(left)placeList(left,document.getElementById('nav-panel'));
}

// ── Returns to the list, timed (the phone layout) ──
// Each return from a conversation to the list keeps a short record, for a lock seen on a phone
// (user report 2026-12-20: 1-2 s with no response after Safari's swipe back): how it came back
// (`swipe`: the browser's back right after a touch at the left edge; `popstate`: another browser
// back; `button`; `edge`: the page's own strip; `key`; `other`), how long the page's handler took,
// a frame heartbeat for 3 s (the first frame's delay, the largest gap after it and every gap over
// 100 ms), the page's own work meanwhile (the drawing functions, the poll, the conversation reads'
// callbacks: per label its count, total and longest; and each run of 16 ms or more), the requests
// started and answered (their kind only), the requests in flight at the return, the first touch and
// click the page got (up to 10 s), the touches in that time, and whether the page was visible.
// Also the page's element count when the thread screen's history entry was pushed and at the
// return: WebKit keeps its picture of the list over the page until the render tree is half what it
// was at the push (pushThread), so a return at less than half (`snapRisk`) is Safari's picture, not
// the page. Timings and labels only: no text, title or pane. The last 30 records stay in this
// browser (localStorage fugue.deck.diag); one that looks like a lock (a frame gap over 250 ms after
// the first frame, a first frame later than 800 ms, a first touch later than 800 ms, or snapRisk) is
// sent to the server at once (nav webDiag: web-diag.jsonl in its state folder), and Settings ▸ Send
// Diagnostics sends them all.
var dgs={cur:null,pushEls:0,pushAt:0,edgeAt:-1e9,inflight:0,KEY:'fugue.deck.diag',KEEP:30,BEAT:3000,WAIT:10000};
function dgNow(){return performance.now();}
function dgEls(){var t=dgNow(),n=document.getElementsByTagName('*').length;return [n,Math.round((dgNow()-t)*10)/10];}
function dgPushed(){try{dgs.pushEls=dgEls()[0];dgs.pushAt=Date.now();}catch(_e){P.log('deck:diag',_e);}}
function dgBegin(how){
  if(dgs.cur)dgEnd(dgs.cur);
  var t0=dgNow(),sa=navigator.standalone;
  var r={at:Math.round(Date.now()/1000),how:how,vis:document.visibilityState,standalone:sa===true?1:sa===false?0:null,t0:t0,edge:Math.round(t0-dgs.edgeAt),
    handler:null,f0:null,frames:0,maxGap:0,gaps:[],tasks:[],sum:{},fetch:[],inflight:dgs.inflight,touch:null,click:null,touches:0,visChanges:[],
    pushEls:dgs.pushEls,pushAgo:dgs.pushAt?Math.round((Date.now()-dgs.pushAt)/1000):null,backEls:null,elsMs:null,depth:0,settled:false,done:false};
  if(how==='popstate'&&r.edge<2000)r.how='swipe';
  dgs.cur=r;var last=0;
  (function beat(){requestAnimationFrame(function(){
    if(r.done)return;var n=dgNow();
    if(!last)r.f0=Math.round(n-t0);else{var g=n-last;if(g>r.maxGap)r.maxGap=g;if(g>100&&r.gaps.length<12)r.gaps.push([Math.round(last-t0),Math.round(g)]);}
    last=n;r.frames++;if(n-t0<dgs.BEAT)beat();else{r.settled=true;if(r.touch!=null)dgEnd(r);}
  });})();
  setTimeout(function(){dgEnd(r);},dgs.WAIT);
  return r;
}
function dgEnd(r){
  if(r.done)return;r.done=true;if(dgs.cur===r)dgs.cur=null;
  var out={v:1,at:r.at,how:r.how,vis:r.vis,standalone:r.standalone,edge:r.edge<60000?r.edge:null,handler:r.handler,f0:r.f0,frames:r.frames,maxGap:Math.round(r.maxGap),gaps:r.gaps,
    tasks:r.tasks,sum:{},fetch:r.fetch,inflight:r.inflight,touch:r.touch,click:r.click,touches:r.touches,visChanges:r.visChanges,pushEls:r.pushEls,backEls:r.backEls,elsMs:r.elsMs,pushAgo:r.pushAgo};
  Object.keys(r.sum).forEach(function(k){var s=r.sum[k];out.sum[k]=[s[0],Math.round(s[1]),Math.round(s[2])];});
  out.snapRisk=(r.how==='swipe'||r.how==='popstate')&&r.pushEls>0&&r.backEls!=null&&r.backEls*2<r.pushEls?1:0;
  out.lock=out.maxGap>250||out.f0!=null&&out.f0>800||out.touch!=null&&out.touch>800||out.snapRisk?1:0;
  var list=dgList();list.push(out);try{localStorage.setItem(dgs.KEY,JSON.stringify(list.slice(-dgs.KEEP)));}catch(_e){P.log('deck:diag',_e);}
  if(out.lock)dgSend([out]).catch(function(e){P.log('deck:diag',e);});
}
function dgList(){try{var l=JSON.parse(localStorage.getItem(dgs.KEY)||'[]');return Array.isArray(l)?l:[];}catch(_e){return [];}}
function dgSend(list){return P.api('POST',{action:'webDiag',reports:list});}
// The page's own work while a record is open: `label`'s runs, timed (a run inside another counts in
// the totals, not as a run of its own).
function dgWrap(label,fn){
  return function(){
    var r=dgs.cur;if(!r||r.done)return fn.apply(this,arguments);
    var t=dgNow();r.depth++;
    try{return fn.apply(this,arguments);}
    finally{
      r.depth--;var ms=dgNow()-t;
      var s=r.sum[label]||(r.sum[label]=[0,0,0]);s[0]++;s[1]+=ms;if(ms>s[2])s[2]=ms;
      if(!r.depth&&ms>=16&&r.tasks.length<40)r.tasks.push([label,Math.round(t-r.t0),Math.round(ms)]);
    }
  };
}
// Back to the list, from wherever it is asked (the popstate handler, the back button, the strip).
(function(){
  var show=phShow;
  phShow=function(screen,fromHistory){
    var r=null;
    if(screen==='list'&&on&&ui.phone&&ph.screen==='thread'){var ty=window.event&&window.event.type;
      r=dgBegin(fromHistory?'popstate':ty==='click'?'button':ty==='touchend'||ty==='touchcancel'?'edge':ty==='keydown'?'key':'other');}
    try{return show.apply(this,arguments);}
    finally{if(r){r.handler=Math.round((dgNow()-r.t0)*10)/10;try{var e=dgEls();r.backEls=e[0];r.elsMs=e[1];}catch(_e){P.log('deck:diag',_e);}}}
  };
  renderSide=dgWrap('renderSide',renderSide);renderHead=dgWrap('renderHead',renderHead);renderBody=dgWrap('renderBody',renderBody);
  renderConv=dgWrap('renderConv',renderConv);renderFootOnly=dgWrap('renderFoot',renderFootOnly);renderInspector=dgWrap('renderInspector',renderInspector);
  tick=dgWrap('tick',tick);tick0=dgWrap('tick0',tick0);select=dgWrap('select',select);phoneViewport=dgWrap('phoneViewport',phoneViewport);
  fetchInfo=dgWrap('fetchInfo',fetchInfo);fetchScreen=dgWrap('fetchScreen',fetchScreen);applySwitches=dgWrap('applySwitches',applySwitches);
  var read=C.fetch;C.fetch=function(pane,s,done,ahead){return read.call(this,pane,s,typeof done==='function'?dgWrap('read',done):done,ahead);};
  // Requests: in flight always (a count); while a record is open, each one's kind (the nav action,
  // else the last part of its path) and when it started and was answered.
  var f0=window.fetch;
  if(f0)window.fetch=function(u,o){
    var r=dgs.cur,e=null;dgs.inflight++;
    if(r&&!r.done&&r.fetch.length<30){
      var url=typeof u==='string'?u:(u&&u.url)||'',seg=url.split('?')[0].split('/').pop()||'',m=/"action":"([A-Za-z]{1,32})"/.exec(o&&typeof o.body==='string'?o.body.slice(0,120):'');
      e=[m?m[1]:/^[a-z][a-zA-Z-]{0,23}$/.test(seg)?seg:'other',Math.round(dgNow()-r.t0),null,0];r.fetch.push(e);
    }
    var p;try{p=f0.apply(this,arguments);}catch(x){dgs.inflight--;throw x;}
    p.then(function(res){dgs.inflight--;if(e){e[2]=Math.round(dgNow()-r.t0);e[3]=res.status;}},function(){dgs.inflight--;if(e){e[2]=Math.round(dgNow()-r.t0);e[3]=-1;}});
    return p;
  };
  document.addEventListener('touchstart',function(e){
    var t=e.touches&&e.touches[0];if(t&&t.clientX<40)dgs.edgeAt=dgNow();
    var r=dgs.cur;if(!r||r.done)return;r.touches++;if(r.touch==null){r.touch=Math.round(dgNow()-r.t0);if(r.settled)dgEnd(r);}
  },{capture:true,passive:true});
  // A tap ends in a click; a touch at the edge the browser took for its swipe back does not.
  document.addEventListener('click',function(){dgs.edgeAt=-1e9;var r=dgs.cur;if(r&&!r.done&&r.click==null)r.click=Math.round(dgNow()-r.t0);},true);
  document.addEventListener('visibilitychange',function(){var r=dgs.cur;if(r&&!r.done&&r.visChanges.length<6)r.visChanges.push([Math.round(dgNow()-r.t0),document.visibilityState]);});
})();
// The settings panel's Send Diagnostics: every record kept, sent; answers how many.
G._wbDeckDiag={list:dgList,send:function(){var l=dgList();return l.length?dgSend(l).then(function(){return l.length;}):Promise.resolve(0);}};

G._wbDeck={mode:setMode,key:deckKey,
  // The page read a tree: the first one is drawn at once. Shown before it (this file ran as the
  // tree was on its way), the list stayed empty until the next tick, 2.5 s later.
  tree:function(){if(on&&!treeSeen)fetchNow();},
  // For tests: the list drawn again from nothing (its cost).
  _redrawList:function(){lastSideKey='';renderSide();},info:function(){return info();},raw:function(seq){keys(seq);},
  // For tests: what deckScreen said of the pane shown (or a stand-in for one, as an app-server's).
  screen:function(j,unpin){if(cur&&(j||unpin)){var r=scr[cur]=scr[cur]||{};if(unpin){r.pin=false;r.k=null;r.j=null;}else{r.j=j;r.pin=true;updateSide(cur,j);}footEl._k=null;renderFootOnly();}return screenOf(cur);},
  switching:function(){return comp.pendingSwitch[cur]||null;},
  // For tests: the model picker's own state (the rail's choice, the search, Show more) and the speed held for the tab.
  picker:function(){var pk=comp.picker;return {open:!!pk,agent:pk&&pk.agent,q:pk&&pk.q,more:!!(pk&&pk.more),speed:cur&&comp.speed[cur]||null};},side:function(){return sideQ[cur]||[];},
  // For tests: the prompt the composer would send for `text` (its quotes and references ahead of
  // it), and the one a handoff of the thread shown would send.
  composed:function(text){return composed(text);},handoffPrompt:function(text){var th=threadOf(cur);return th?handoffPrompt(th,text,true):null;},
  // For tests: the sidebar's icons. Per role (DeckSidebarSymbols' names) the SF Symbols drawn
  // ("name size weight"), and per row its tile (the program's) or Activity's agent tile.
  icons:function(){
    function of(sel){var out=[];Array.prototype.forEach.call(root.querySelectorAll(sel),function(n){var v=n.getAttribute('data-sf');if(out.indexOf(v)<0)out.push(v);});return out;}
    var r={newTab:of('.dw-band .dw-ibtn:nth-child(1) [data-sf]'),commandPalette:of('.dw-band .dw-ibtn:nth-child(2) [data-sf]'),activity:of('.dw-band .dw-ibtn:nth-child(3) [data-sf]'),
      sidebarToggle:of('.dw-chrome [data-sf]'),thisMac:of('.dw-host[data-host="local"] .hi [data-sf]'),remoteHost:of('.dw-host:not([data-host="local"]) .hi [data-sf]'),
      hostFold:of('.dw-host .hc [data-sf]'),hostNewSession:of('.dw-host .hs [data-sf]'),hostMenu:of('.dw-host .hm [data-sf]'),
      sessionNewTab:of('.dw-ghead [data-act="newtab"] [data-sf]'),sessionFold:of('.dw-ghead .chev [data-sf],.dw-agroup .chev [data-sf]'),
      pinnedHeader:of('.dw-pinhead [data-sf]'),rowPin:of('.dw-pinmark [data-sf]'),todo:of('.dw-todo [data-sf]'),close:of('.dw-x [data-sf]'),draft:of('.dw-row.draft .dw-tile [data-sf]'),
      filter:of('.dw-filter:not(.active)>.dw-ibtn [data-sf]'),filterOn:of('.dw-filter.active>.dw-ibtn [data-sf]'),clearFilter:of('.dw-filter .clr [data-sf]'),
      newSession:of('.dw-sfoot>.dw-ibtn:not(.gp) [data-sf]'),addRemoteHost:of('.dw-sfoot>.dw-ibtn.gp [data-sf]')};
    var rows=Array.prototype.map.call(listEl.querySelectorAll('.dw-row'),function(n){var t=n.querySelector('[data-icon],[data-brand]'),g=n.closest('.dw-group');
      return {pane:n.getAttribute('data-pane'),session:g&&g.querySelector('.gn')?g.querySelector('.gn').textContent:'',tile:t&&t.getAttribute('data-icon'),agentTile:t&&t.getAttribute('data-brand'),
        light:!!(n.querySelector('.dw-tile img')&&/-l\.png$/.test(n.querySelector('.dw-tile img').src))};});
    return {symbols:r,rows:rows,eyeDot:!!(eyeDot&&!eyeDot.hidden)};
  },
  // For tests: the sidebar menus' symbols, in order (a submenu's after its own), with their labels.
  menus:function(){
    function flat(items){var out=[];(items||[]).forEach(function(it){if(!it||it==='-'||it.hidden)return;out.push([it.label,it.ic||null]);if(it.submenu)out=out.concat(flat(it.submenu));});return out;}
    var t=P.tree()||{},th=threads(t)[0],ss=t.sessions||[],hs=t.hosts||[];
    return {tab:th?flat(tabMenu(th)):null,session:ss[0]?flat(sessionMenu(ss[0])):null,localHost:flat(hostMenu('local')),
      remoteHost:hs.filter(function(h){return h.state==='connected';}).map(function(h){return flat(hostMenu(h.id));})[0]||null,background:flat(backgroundMenu())};
  },
  // For tests: what is shown, as lists.
  state:function(){
    var s=cur&&S(cur);
    return {on:on,phone:ui.phone,screen:ui.phone?ph.screen:null,keyboard:!!(root&&root.classList.contains('kb')),pane:cur,draft:!!pendingTab(cur),side:ui.side,activityMode:ui.activity,pins:ui.pins.slice(),inspector:inspOpen(),
      head:headEl?headEl.textContent:'',placeholder:ta?ta.placeholder:'',model:modelBtn?modelBtn.textContent:'',cards:Array.prototype.map.call(cardsEl?cardsEl.children:[],function(n){return [n.className,n.textContent];}),
      groups:Array.prototype.map.call(listEl?listEl.querySelectorAll('.dw-ghead .gn,.dw-pinhead,.dw-host .hn,.dw-agroup'):[],function(n){return n.textContent;}),rows:Array.prototype.map.call(listEl?listEl.querySelectorAll('.dw-row'):[],function(r){return [r.getAttribute('data-pane'),(r.querySelector('.dw-cap')||r.querySelector('.dp-l1 b')).textContent,r.classList.contains('sel')];}),
      turns:s&&s.t?C.rows(s.t):null,raw:s&&s.t?s.t.turns.length:0,activity:s&&s.t&&s.t.activity,background:s&&s.t&&s.t.background&&s.t.background.phase||null,inputActivity:cur&&!pendingTab(cur)?inputActivity(cur):null,goal:s&&s.t&&s.t.goal_state||null,
      tools:s&&s.t?C.tools(s.t):null,earlier:s&&s.t?s.t.earlier_offset:null,source:s&&s.t&&s.t.source,
      shown:Array.prototype.map.call(colEl?colEl.children:[],function(n){return [n.className,n.textContent];}),pending:(pend[cur]||[]).map(function(p){return [p.text,!!p.queued,!!p.sent];}),sendErr:s&&s.sendErr||''};
  }};
})();
G._wbPalette={menuIcons:MI,hoverCard:buildHoverCard,placeHoverCard:placeHoverCard,run:runBound,sound:stateSound,jumpToPrompt:jumpToPrompt,open:open,toggle:toggle,close:close,isOpen:function(){return st.open;},openPage:function(p){open(p);},
  rename:function(kind,id){openRename(kind,id,false);},theme:function(){open({id:'theme'});},goToDirectory:function(){openGoToDirectory(false);},
  state:function(){return {open:st.open,page:st.page&&st.page.id,query:st.query,sel:st.sel,rows:st.rows.map(function(r){return r.v?r.t:T(r.t);})};}};
})(typeof window!=='undefined'?window:this);
