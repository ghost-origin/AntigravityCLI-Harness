(function () {
  var feedEl = document.getElementById('feed');
  var statusDot = document.getElementById('statusDot');
  var convDropdown = document.getElementById('convDropdown');
  var convTrigger = document.getElementById('convTrigger');
  var convTriggerText = document.getElementById('convTriggerText');
  var convMenu = document.getElementById('convMenu');
  var convCtxMenu = document.getElementById('convCtxMenu');
  var btnFilter = document.getElementById('btnFilter');
  var btnAutoScroll = document.getElementById('btnAutoScroll');
  var btnTheme = document.getElementById('btnTheme');
  var btnLayoutRight = document.getElementById('btnLayoutRight');
  var btnLayoutTop = document.getElementById('btnLayoutTop');
  var btnPin = document.getElementById('btnPin');
  var metricGpuWrap = document.getElementById('metricGpuWrap');
  var metricGpuVal = document.getElementById('metricGpuVal');
  var metricVramWrap = document.getElementById('metricVramWrap');
  var metricVramVal = document.getElementById('metricVramVal');
  var metricRamWrap = document.getElementById('metricRamWrap');
  var metricRamVal = document.getElementById('metricRamVal');
  var clipBanner = document.getElementById('clipBanner');
  var clipImg = document.getElementById('clipImg');
  var clipName = document.getElementById('clipName');
  var btnClipClear = document.getElementById('btnClipClear');
  var lightbox = document.getElementById('lightbox');
  var lightboxImg = document.getElementById('lightboxImg');
  var lightboxCaption = document.getElementById('lightboxCaption');
  var lightboxClose = document.getElementById('lightboxClose');
  var toastEl = document.getElementById('toast');

  var state = {
    snapshot: null,
    formulasOnly: false,
    autoScroll: true,
    toastTimer: null,
    mermaidSeq: 0,
    menuOpen: false,
    ctxConv: null,
    topmost: false,
    layout: 'right',
    activeConvId: '',
    qaStatus: {},
    qaCollapsed: {},
    qaFocus: null
  };

  function applyLayoutUI(layout) {
    var mode = (layout === 'top') ? 'top' : 'right';
    state.layout = mode;
    document.documentElement.setAttribute('data-layout', mode);
    if (btnLayoutRight) {
      btnLayoutRight.classList.toggle('active', mode === 'right');
      btnLayoutRight.setAttribute('aria-pressed', mode === 'right' ? 'true' : 'false');
    }
    if (btnLayoutTop) {
      btnLayoutTop.classList.toggle('active', mode === 'top');
      btnLayoutTop.setAttribute('aria-pressed', mode === 'top' ? 'true' : 'false');
    }
  }

  function switchLayout(targetLayout) {
    var mode = (targetLayout === 'top') ? 'top' : 'right';
    if (state.layout === mode) return;
    fetch('/api/layout', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ layout: mode })
    }).then(function (r) { return r.json(); }).then(function (res) {
      if (res && res.ok) {
        applyLayoutUI(res.layout);
        showToast(res.layout === 'top' ? '已切换为终端上方竖直堆叠布局' : '已切换为右侧侧边栏布局');
      } else {
        showToast('布局切换失败');
      }
    }).catch(function () {
      showToast('布局切换请求失败');
    });
  }

  function applyTopmostUI(enabled) {
    state.topmost = !!enabled;
    btnPin.classList.toggle('pinned', state.topmost);
    btnPin.setAttribute('aria-pressed', state.topmost ? 'true' : 'false');
    btnPin.title = state.topmost ? '已置顶终端与侧边栏（点击取消置顶）' : '固定终端与侧边栏到桌面最上层';
  }

  function setMetricLevel(el, pct) {
    el.classList.remove('warn', 'high');
    if (pct >= 85) el.classList.add('high');
    else if (pct >= 60) el.classList.add('warn');
  }

  function updateMetricsUI(m) {
    if (!m) return;
    if (m.gpu_available && typeof m.gpu_pct === 'number') {
      metricGpuWrap.classList.remove('hidden');
      metricGpuVal.textContent = m.gpu_pct + '%';
      setMetricLevel(metricGpuVal, m.gpu_pct);
      metricGpuWrap.title = (m.gpu_name ? (m.gpu_name + ' · ') : '') + 'GPU 计算利用率 ' + m.gpu_pct + '%';
    } else {
      metricGpuWrap.classList.add('hidden');
    }
    if (m.gpu_available && typeof m.vram_pct === 'number') {
      metricVramWrap.classList.remove('hidden');
      metricVramVal.textContent = m.vram_pct + '%';
      setMetricLevel(metricVramVal, m.vram_pct);
      metricVramWrap.title = '显存占用 ' + m.vram_used_gb + ' / ' + m.vram_total_gb + ' GB (' + m.vram_pct + '%)';
    } else {
      metricVramWrap.classList.add('hidden');
    }
    if (typeof m.ram_pct === 'number') {
      metricRamWrap.classList.remove('hidden');
      metricRamVal.textContent = m.ram_pct + '%';
      setMetricLevel(metricRamVal, m.ram_pct);
      metricRamWrap.title = '系统内存占用 ' + m.ram_used_gb + ' / ' + m.ram_total_gb + ' GB (' + m.ram_pct + '%)';
    }
  }

  function getTheme() {
    return document.documentElement.getAttribute('data-theme') || 'dark';
  }

  function initMermaid(theme) {
    if (!window.mermaid) return;
    try {
      window.mermaid.initialize({
        startOnLoad: false,
        securityLevel: 'loose',
        theme: theme === 'dark' ? 'dark' : 'default'
      });
    } catch (e) {}
  }

  function renderMermaidBlocks() {
    if (!window.mermaid) return;
    initMermaid(getTheme());
    var nodes = feedEl.querySelectorAll('.mermaid-canvas[data-mermaid-src]');
    nodes.forEach(function (node) {
      var src = node.getAttribute('data-mermaid-src') || '';
      if (!src) return;
      state.mermaidSeq += 1;
      var id = 'agy-mmd-' + state.mermaidSeq;
      window.mermaid.render(id, src).then(function (res) {
        node.innerHTML = res.svg;
      }).catch(function () {
        node.innerHTML = '<pre class="mermaid-fallback"><code>' + window.AgyMathMarkdown.escapeHtml(src) + '</code></pre>';
      });
    });
  }

  function openSvgLightbox(svgEl, caption) {
    if (!svgEl) return;
    var cloned = svgEl.cloneNode(true);
    cloned.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
    var bg = getTheme() === 'dark' ? '#151920' : '#ffffff';
    cloned.style.background = bg;
    var xml = new XMLSerializer().serializeToString(cloned);
    var url = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(xml);
    openLightbox(url, caption || 'Mermaid 图表');
  }

  function showToast(msg) {
    toastEl.textContent = msg;
    toastEl.classList.remove('hidden');
    clearTimeout(state.toastTimer);
    state.toastTimer = setTimeout(function () {
      toastEl.classList.add('hidden');
    }, 1800);
  }

  function copyText(text, label) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(function () {
        showToast(label || '已复制 LaTeX');
      }).catch(function () {
        fallbackCopy(text, label);
      });
    } else {
      fallbackCopy(text, label);
    }
  }

  function fallbackCopy(text, label) {
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    try {
      document.execCommand('copy');
      showToast(label || '已复制 LaTeX');
    } finally {
      document.body.removeChild(ta);
    }
  }

  function applyTheme(theme) {
    document.documentElement.setAttribute('data-theme', theme);
    btnTheme.textContent = theme === 'dark' ? '浅色' : '深色';
    try { localStorage.setItem('agy-sidebar-theme', theme); } catch (e) {}
  }

  applyTheme((function () {
    try { return localStorage.getItem('agy-sidebar-theme') || 'dark'; } catch (e) { return 'dark'; }
  })());

  btnTheme.addEventListener('click', function () {
    var cur = getTheme();
    applyTheme(cur === 'dark' ? 'light' : 'dark');
    renderFeed();
  });

  if (btnLayoutRight) {
    btnLayoutRight.addEventListener('click', function () {
      switchLayout('right');
    });
  }

  if (btnLayoutTop) {
    btnLayoutTop.addEventListener('click', function () {
      switchLayout('top');
    });
  }

  btnPin.addEventListener('click', function () {
    var next = !state.topmost;
    fetch('/api/topmost', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ enabled: next })
    }).then(function (r) { return r.json(); }).then(function (res) {
      if (res && res.ok) {
        applyTopmostUI(res.topmost);
        showToast(res.topmost ? '已固定终端与侧边栏到最上层' : '已取消置顶');
      }
    }).catch(function () {
      showToast('置顶切换失败');
    });
  });

  btnFilter.addEventListener('click', function () {
    state.formulasOnly = !state.formulasOnly;
    btnFilter.classList.toggle('active', state.formulasOnly);
    btnFilter.textContent = state.formulasOnly ? '仅公式与图表' : '全部对话';
    renderFeed();
  });

  btnAutoScroll.addEventListener('click', function () {
    state.autoScroll = !state.autoScroll;
    btnAutoScroll.classList.toggle('active', state.autoScroll);
    if (state.autoScroll) {
      feedEl.scrollTop = feedEl.scrollHeight;
    }
  });

  feedEl.addEventListener('scroll', function () {
    var nearBottom = feedEl.scrollHeight - feedEl.scrollTop - feedEl.clientHeight < 60;
    if (!nearBottom && state.autoScroll) {
      state.autoScroll = false;
      btnAutoScroll.classList.remove('active');
    }
  });

  function closeMenus() {
    state.menuOpen = false;
    state.ctxConv = null;
    convMenu.classList.add('hidden');
    convCtxMenu.classList.add('hidden');
  }

  function closeCtxMenu() {
    state.ctxConv = null;
    convCtxMenu.classList.add('hidden');
  }

  function selectConversation(convId) {
    fetch('/api/select', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ conv_id: convId })
    });
    closeMenus();
  }

  function openConversationInTerminal(conv) {
    if (!conv || !conv.id) return;
    fetch('/api/open-terminal', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ conv_id: conv.id })
    }).then(function (r) { return r.json(); }).then(function (res) {
      if (res && res.ok) {
        showToast('已在新标签页打开: ' + (conv.title || conv.id.slice(0, 8)));
      } else {
        showToast('打开新标签页失败: ' + ((res && res.error) || '未知错误'));
      }
    }).catch(function () {
      showToast('打开新终端请求失败');
    });
    closeMenus();
  }

  convTrigger.addEventListener('click', function (e) {
    e.stopPropagation();
    closeCtxMenu();
    state.menuOpen = !state.menuOpen;
    convMenu.classList.toggle('hidden', !state.menuOpen);
  });

  document.addEventListener('click', function (e) {
    if (!convDropdown.contains(e.target) && !convCtxMenu.contains(e.target)) {
      closeMenus();
    } else if (!convCtxMenu.contains(e.target)) {
      closeCtxMenu();
    }
  });

  convCtxMenu.addEventListener('click', function (e) {
    var btn = e.target.closest('[data-ctx-action]');
    if (!btn || !state.ctxConv) return;
    var action = btn.getAttribute('data-ctx-action');
    var target = state.ctxConv;
    if (action === 'open-terminal') {
      openConversationInTerminal(target);
    } else if (action === 'select-sidebar') {
      selectConversation(target.id);
    } else if (action === 'copy-id') {
      copyText(target.id, '已复制会话 ID');
      closeCtxMenu();
    }
  });

  btnClipClear.addEventListener('click', function () {
    fetch('/api/clipboard/clear', { method: 'POST' });
    clipBanner.classList.add('hidden');
  });

  function openLightbox(src, caption) {
    lightboxImg.src = src;
    lightboxCaption.textContent = caption || '';
    lightbox.classList.remove('hidden');
  }

  function closeLightbox() {
    lightbox.classList.add('hidden');
    lightboxImg.src = '';
  }

  lightboxClose.addEventListener('click', closeLightbox);
  lightbox.addEventListener('click', function (e) {
    if (e.target === lightbox) closeLightbox();
  });
  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') {
      closeLightbox();
      closeMenus();
    }
  });

  clipImg.addEventListener('click', function () {
    openLightbox(clipImg.src, clipName.textContent || '剪贴板图片');
  });

  function updateClipboardBanner(meta) {
    if (meta && meta.has_image && meta.url) {
      clipImg.src = meta.url;
      clipName.textContent = meta.name || 'clipboard';
      clipBanner.classList.remove('hidden');
    } else {
      clipBanner.classList.add('hidden');
    }
  }

  function formatShortDate(mtimeSec) {
    if (!mtimeSec) return '';
    try {
      var d = new Date(mtimeSec * 1000);
      var m = String(d.getMonth() + 1).padStart(2, '0');
      var day = String(d.getDate()).padStart(2, '0');
      var hh = String(d.getHours()).padStart(2, '0');
      var mm = String(d.getMinutes()).padStart(2, '0');
      return m + '-' + day + ' ' + hh + ':' + mm;
    } catch (e) {
      return '';
    }
  }

  function showConvCtxMenu(x, y, conv) {
    state.ctxConv = conv;
    convCtxMenu.classList.remove('hidden');
    var mw = convCtxMenu.offsetWidth || 200;
    var mh = convCtxMenu.offsetHeight || 110;
    var left = Math.min(x, window.innerWidth - mw - 8);
    var top = Math.min(y, window.innerHeight - mh - 8);
    convCtxMenu.style.left = Math.max(8, left) + 'px';
    convCtxMenu.style.top = Math.max(8, top) + 'px';
  }

  function updateConversations(snap) {
    var convs = snap.conversations || [];
    var activeObj = null;
    for (var i = 0; i < convs.length; i++) {
      if (convs[i].id === snap.active_conv) {
        activeObj = convs[i];
        break;
      }
    }

    if (snap.auto_follow) {
      var activeLabel = activeObj && activeObj.title ? activeObj.title : '';
      convTriggerText.textContent = activeLabel ? ('自动跟随 · ' + activeLabel) : '自动跟随最新会话';
    } else if (activeObj) {
      convTriggerText.textContent = activeObj.title || activeObj.id.slice(0, 8);
    } else {
      convTriggerText.textContent = snap.active_conv ? snap.active_conv.slice(0, 8) : '选择会话';
    }

    var frag = document.createDocumentFragment();
    var hint = document.createElement('div');
    hint.className = 'conv-menu-hint';
    hint.textContent = '左键切换侧边栏预览 · 右键在新标签页打开会话';
    frag.appendChild(hint);

    var autoBtn = document.createElement('button');
    autoBtn.type = 'button';
    autoBtn.className = 'conv-item' + (snap.auto_follow ? ' selected' : '');
    autoBtn.innerHTML = '<span class="conv-item-title">自动跟随最新会话</span>';
    autoBtn.addEventListener('click', function () { selectConversation('auto'); });
    frag.appendChild(autoBtn);

    var sep = document.createElement('div');
    sep.className = 'conv-sep';
    frag.appendChild(sep);

    convs.forEach(function (c) {
      var btn = document.createElement('button');
      btn.type = 'button';
      var isSelected = (!snap.auto_follow && c.id === snap.active_conv);
      btn.className = 'conv-item' + (isSelected ? ' selected' : '');
      var titleText = c.title || c.id.slice(0, 8);
      var curTag = c.id === snap.active_conv ? '<span class="conv-item-tag">当前</span>' : '';
      var wsLabel = c.workspace_name || c.id.slice(0, 8);
      btn.innerHTML =
        '<span class="conv-item-title">' + window.AgyMathMarkdown.escapeHtml(titleText) + curTag + '</span>' +
        '<span class="conv-item-meta"><span>' + window.AgyMathMarkdown.escapeHtml(wsLabel) + '</span><span>' + formatShortDate(c.mtime) + '</span></span>';
      btn.title = titleText + (c.workspace ? ('\n' + c.workspace) : '');
      btn.addEventListener('click', function () {
        selectConversation(c.id);
      });
      btn.addEventListener('contextmenu', function (ev) {
        ev.preventDefault();
        ev.stopPropagation();
        showConvCtxMenu(ev.clientX, ev.clientY, c);
      });
      frag.appendChild(btn);
    });

    convMenu.innerHTML = '';
    convMenu.appendChild(frag);
  }

  function formatTime(iso) {
    if (!iso) return '';
    try {
      var d = new Date(iso);
      return d.toLocaleTimeString('zh-CN', { hour12: false });
    } catch (e) {
      return '';
    }
  }

  function resolveQuestionCollapsed(msg) {
    var qid = msg.id || ('q-' + msg.step_index);
    var isDone = !!msg.completed;
    if (!(qid in state.qaStatus)) {
      state.qaStatus[qid] = isDone;
      state.qaCollapsed[qid] = isDone;
    } else if (!state.qaStatus[qid] && isDone) {
      state.qaStatus[qid] = true;
      state.qaCollapsed[qid] = true;
    } else if (state.qaStatus[qid] && !isDone) {
      state.qaStatus[qid] = false;
      state.qaCollapsed[qid] = false;
    }
    return !!state.qaCollapsed[qid];
  }

  function stripRecommendedPrefix(text) {
    return String(text || '').replace(/^\(Recommended\)\s*/i, '').trim();
  }

  function isOptionChosen(optText, answerText, isMulti) {
    var ans = String(answerText || '').trim();
    if (!ans) return false;
    var optRaw = String(optText || '').trim();
    var optClean = stripRecommendedPrefix(optRaw);
    var ansClean = stripRecommendedPrefix(ans);
    if (ans === optRaw || ansClean === optClean) return true;
    if (isMulti && optClean) {
      if (ans.indexOf(optRaw) >= 0 || ansClean.indexOf(optClean) >= 0) return true;
      var parts = ans.split(/[\n,;；]+/).map(function (s) { return stripRecommendedPrefix(s); });
      return parts.indexOf(optClean) >= 0;
    }
    return false;
  }

  function applyQaFocusUI(focus) {
    state.qaFocus = (focus && focus.qa_id) ? focus : null;
    var cards = feedEl.querySelectorAll('.card.question');
    cards.forEach(function (card) {
      card.querySelectorAll('.qa-item.active-q').forEach(function (el) { el.classList.remove('active-q'); });
      card.querySelectorAll('.qa-option.focused, .qa-option.live-checked').forEach(function (el) {
        el.classList.remove('focused', 'live-checked');
        var idxEl = el.querySelector('.qa-opt-idx');
        if (idxEl && !el.classList.contains('chosen')) {
          var orig = el.getAttribute('data-orig-idx') || '';
          if (orig) idxEl.textContent = orig;
        }
      });
    });

    if (!state.qaFocus) return;
    var targetCard = null;
    for (var i = 0; i < cards.length; i++) {
      if (cards[i].getAttribute('data-qa-id') === state.qaFocus.qa_id && cards[i].classList.contains('qa-pending')) {
        targetCard = cards[i];
        break;
      }
    }
    if (!targetCard) return;

    var activeQ = Number(state.qaFocus.active_question || 1);
    var focusedOpt = Number(state.qaFocus.focused_option || 0);
    var checkedList = Array.isArray(state.qaFocus.checked_options) ? state.qaFocus.checked_options : [];

    var qItem = targetCard.querySelector('.qa-item[data-q-index="' + activeQ + '"]');
    if (!qItem) return;
    qItem.classList.add('active-q');

    checkedList.forEach(function (num) {
      var chkEl = qItem.querySelector('.qa-option[data-opt-index="' + num + '"]');
      if (chkEl) {
        chkEl.classList.add('live-checked');
        var idxEl = chkEl.querySelector('.qa-opt-idx');
        if (idxEl) idxEl.textContent = '✓';
      }
    });

    if (focusedOpt > 0) {
      var focEl = qItem.querySelector('.qa-option[data-opt-index="' + focusedOpt + '"]');
      if (focEl) {
        focEl.classList.add('focused');
        var fRect = focEl.getBoundingClientRect();
        var cRect = feedEl.getBoundingClientRect();
        if (fRect.top < cRect.top + 8 || fRect.bottom > cRect.bottom - 8) {
          focEl.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
        }
      }
    }
  }

  function renderQuestionCard(msg) {
    var questions = Array.isArray(msg.questions) ? msg.questions : [];
    var qid = msg.id || ('q-' + msg.step_index);
    var isDone = !!msg.completed;
    var collapsed = resolveQuestionCollapsed(msg);

    var card = document.createElement('article');
    card.className = 'card question ' + (isDone ? 'qa-completed' : 'qa-pending') + (collapsed ? ' collapsed' : '');
    card.setAttribute('data-qa-id', qid);

    var firstQ = questions.length > 0 ? String(questions[0].question || '').replace(/\s+/g, ' ').trim() : '交互提问';
    var preview = firstQ.length > 68 ? (firstQ.slice(0, 68) + '...') : firstQ;
    var countTag = questions.length > 1 ? ('<span class="qa-count">' + questions.length + ' 题</span>') : '';
    var statusText = isDone ? '已完成' : '待回答';
    var timeText = formatTime(msg.created_at);

    var headBtn = document.createElement('button');
    headBtn.type = 'button';
    headBtn.className = 'qa-head';
    headBtn.setAttribute('aria-expanded', collapsed ? 'false' : 'true');
    headBtn.title = collapsed ? '点击展开提问详情' : '点击折叠提问详情';
    headBtn.innerHTML =
      '<span class="qa-head-left">' +
        '<span class="qa-chevron">' + (collapsed ? '▸' : '▾') + '</span>' +
        '<span class="role-badge">提问</span>' +
        '<span class="qa-status ' + (isDone ? 'done' : 'pending') + '">' + statusText + '</span>' +
        countTag +
        '<span class="qa-preview">' + window.AgyMathMarkdown.escapeHtml(preview) + '</span>' +
      '</span>' +
      '<span class="qa-head-right">' +
        (timeText ? ('<span class="qa-time">' + window.AgyMathMarkdown.escapeHtml(timeText) + '</span>') : '') +
      '</span>';

    headBtn.addEventListener('click', function () {
      var nextCollapsed = !card.classList.contains('collapsed');
      state.qaCollapsed[qid] = nextCollapsed;
      card.classList.toggle('collapsed', nextCollapsed);
      headBtn.setAttribute('aria-expanded', nextCollapsed ? 'false' : 'true');
      headBtn.title = nextCollapsed ? '点击展开提问详情' : '点击折叠提问详情';
      var chev = headBtn.querySelector('.qa-chevron');
      if (chev) chev.textContent = nextCollapsed ? '▸' : '▾';
    });
    card.appendChild(headBtn);

    var body = document.createElement('div');
    body.className = 'card-body qa-body';

    questions.forEach(function (q, qIdx) {
      var block = document.createElement('div');
      block.className = 'qa-item';
      block.setAttribute('data-q-index', String(qIdx + 1));

      var qHeader = document.createElement('div');
      qHeader.className = 'qa-q-header';
      var multiBadge = q.is_multi_select ? '<span class="qa-multi-badge">多选</span>' : '<span class="qa-single-badge">单选</span>';
      var qParsed = window.AgyMathMarkdown.renderMarkdownWithMath(q.question || '');
      qHeader.innerHTML =
        '<div class="qa-q-meta"><span class="qa-q-num">Q' + (qIdx + 1) + '</span>' + multiBadge + '</div>' +
        '<div class="qa-q-text">' + qParsed.html + '</div>';
      block.appendChild(qHeader);

      var opts = Array.isArray(q.options) ? q.options : [];
      if (opts.length > 0 || !isDone) {
        var optList = document.createElement('ol');
        optList.className = 'qa-options';
        opts.forEach(function (opt, oIdx) {
          var isRec = /^\(Recommended\)\s*/i.test(opt);
          var cleanOpt = isRec ? stripRecommendedPrefix(opt) : opt;
          var chosen = isDone && isOptionChosen(opt, q.answer, q.is_multi_select);
          var optParsed = window.AgyMathMarkdown.renderMarkdownWithMath(cleanOpt);
          var numStr = String(oIdx + 1);

          var li = document.createElement('li');
          li.className = 'qa-option' + (chosen ? ' chosen' : '') + (q.is_multi_select ? ' multi' : '');
          li.setAttribute('data-opt-index', numStr);
          li.setAttribute('data-orig-idx', numStr);
          li.innerHTML =
            '<span class="qa-opt-idx">' + (chosen ? '✓' : numStr) + '</span>' +
            '<div class="qa-opt-content">' +
              (isRec ? '<span class="qa-rec-badge">推荐</span>' : '') +
              '<div class="qa-opt-text">' + optParsed.html + '</div>' +
            '</div>';
          optList.appendChild(li);
        });

        if (!isDone) {
          var writeIdx = String(opts.length + 1);
          var wLi = document.createElement('li');
          wLi.className = 'qa-option qa-writein' + (q.is_multi_select ? ' multi' : '');
          wLi.setAttribute('data-opt-index', writeIdx);
          wLi.setAttribute('data-orig-idx', writeIdx);
          wLi.innerHTML =
            '<span class="qa-opt-idx">' + writeIdx + '</span>' +
            '<div class="qa-opt-content"><div class="qa-opt-text">自定义输入 (Write-in...)</div></div>';
          optList.appendChild(wLi);
        }

        block.appendChild(optList);
      }

      if (isDone && q.answer) {
        var ansBox = document.createElement('div');
        ansBox.className = 'qa-answer-box';
        var ansParsed = window.AgyMathMarkdown.renderMarkdownWithMath(q.answer);
        ansBox.innerHTML = '<span class="qa-answer-label">已回答</span><div class="qa-answer-text">' + ansParsed.html + '</div>';
        block.appendChild(ansBox);
      } else if (isDone && !q.answer && !msg.answer_raw) {
        var emptyBox = document.createElement('div');
        emptyBox.className = 'qa-answer-box qa-answer-empty';
        emptyBox.innerHTML = '<span class="qa-answer-label">未选择</span><div class="qa-answer-text">终端提交时未勾选选项或已跳过此题</div>';
        block.appendChild(emptyBox);
      }

      body.appendChild(block);
    });

    if (isDone && msg.answer_raw) {
      var rawBox = document.createElement('div');
      rawBox.className = 'qa-answer-box';
      rawBox.innerHTML = '<span class="qa-answer-label">结果</span><div class="qa-answer-text">' + window.AgyMathMarkdown.escapeHtml(msg.answer_raw) + '</div>';
      body.appendChild(rawBox);
    }

    if (!isDone) {
      var foot = document.createElement('div');
      foot.className = 'qa-hint';
      foot.textContent = '请在终端中选择或输入回答，完成后此提问将自动折叠';
      body.appendChild(foot);
    }

    card.appendChild(body);
    return card;
  }

  function renderFeed() {
    var snap = state.snapshot;
    if (!snap || !snap.messages || snap.messages.length === 0) {
      feedEl.innerHTML = '<div class="empty-state">等待 Antigravity CLI 会话输出...</div>';
      return;
    }

    var frag = document.createDocumentFragment();
    var renderedCards = 0;

    snap.messages.forEach(function (msg) {
      if (msg.role === 'question') {
        if (state.formulasOnly && msg.completed) {
          var combined = (msg.questions || []).map(function (q) {
            return (q.question || '') + '\n' + (q.options || []).join('\n');
          }).join('\n');
          var qCheck = window.AgyMathMarkdown.renderMarkdownWithMath(combined);
          if (qCheck.mathCount === 0 && qCheck.mermaidCount === 0) {
            return;
          }
        }
        frag.appendChild(renderQuestionCard(msg));
        renderedCards += 1;
        return;
      }

      var parsed = window.AgyMathMarkdown.renderMarkdownWithMath(msg.content || '');
      var hasMedia = (msg.media && msg.media.length > 0) || /<img\b/i.test(parsed.html) || parsed.mermaidCount > 0;
      if (state.formulasOnly && parsed.mathCount === 0 && !hasMedia) {
        return;
      }

      var card = document.createElement('article');
      card.className = 'card ' + msg.role;

      var head = document.createElement('div');
      head.className = 'card-head';
      var roleLabel = msg.role === 'user' ? '你' : 'Antigravity';
      head.innerHTML =
        '<span><span class="role-badge">' + roleLabel + '</span> · ' + formatTime(msg.created_at) + '</span>' +
        '<button type="button" class="copy-msg-btn" title="复制整条消息的原始 Markdown 与 LaTeX">复制原文</button>';
      head.querySelector('.copy-msg-btn').addEventListener('click', function () {
        copyText(msg.content || '', '已复制整条 Markdown 原文');
      });
      card.appendChild(head);

      var body = document.createElement('div');
      body.className = 'card-body';
      if (state.formulasOnly && parsed.mathItems.length > 0 && parsed.mermaidCount === 0) {
        body.innerHTML = parsed.mathItems.map(function (it) {
          return window.AgyMathMarkdown.renderKatexToken({ tex: it.tex, display: true });
        }).join('');
      } else if (parsed.html) {
        body.innerHTML = parsed.html;
      }
      card.appendChild(body);

      if (msg.media && msg.media.length > 0) {
        var grid = document.createElement('div');
        grid.className = 'media-grid';
        msg.media.forEach(function (m) {
          var item = document.createElement('div');
          item.className = 'media-item';
          var img = document.createElement('img');
          img.src = m.url;
          img.alt = m.name || 'image';
          img.addEventListener('click', function () {
            openLightbox(m.url, m.name || m.uri);
          });
          var cap = document.createElement('div');
          cap.className = 'media-caption';
          cap.textContent = m.name || m.uri;
          item.appendChild(img);
          item.appendChild(cap);
          grid.appendChild(item);
        });
        card.appendChild(grid);
      }

      frag.appendChild(card);
      renderedCards += 1;
    });

    feedEl.innerHTML = '';
    if (renderedCards === 0) {
      feedEl.innerHTML = '<div class="empty-state">当前会话暂无公式或图表</div>';
    } else {
      feedEl.appendChild(frag);
      renderMermaidBlocks();
      if (state.qaFocus) {
        applyQaFocusUI(state.qaFocus);
      }
    }

    if (state.autoScroll) {
      feedEl.scrollTop = feedEl.scrollHeight;
    }
  }

  // Delegated click handlers for formula copy, mermaid actions & inline images
  feedEl.addEventListener('click', function (e) {
    var mmdBtn = e.target.closest('[data-mermaid-action]');
    if (mmdBtn) {
      var mwrap = mmdBtn.closest('.mermaid-block-wrap');
      if (!mwrap) return;
      var action = mmdBtn.getAttribute('data-mermaid-action');
      if (action === 'copy') {
        copyText(mwrap.getAttribute('data-mermaid-src') || '', '已复制 Mermaid 源码');
      } else if (action === 'zoom') {
        openSvgLightbox(mwrap.querySelector('svg'), 'Mermaid 图表');
      }
      return;
    }

    var mmdSvg = e.target.closest('.mermaid-canvas svg');
    if (mmdSvg) {
      openSvgLightbox(mmdSvg, 'Mermaid 图表');
      return;
    }

    var copyBtn = e.target.closest('.math-copy-btn');
    if (copyBtn) {
      var wrap = copyBtn.closest('.math-block-wrap');
      if (!wrap) return;
      var tex = wrap.getAttribute('data-latex') || '';
      var mode = copyBtn.getAttribute('data-copy-mode');
      var out = mode === 'raw' ? tex : '$$\n' + tex + '\n$$';
      copyText(out, mode === 'raw' ? '已复制纯 LaTeX 公式' : '已复制 $$ 公式');
      return;
    }

    var inlineMath = e.target.closest('.math-inline-wrap');
    if (inlineMath) {
      var sel = window.getSelection();
      if (sel && sel.toString().length > 0) return;
      var itex = inlineMath.getAttribute('data-latex') || '';
      var iout = e.altKey ? itex : '$' + itex + '$';
      copyText(iout, e.altKey ? '已复制纯 LaTeX' : '已复制 $...$ 公式');
      return;
    }

    if (e.target.tagName === 'IMG' && e.target.closest('.card-body')) {
      openLightbox(e.target.src, e.target.alt || '');
    }
  });

  function connectSSE() {
    var es = new EventSource('/api/events');
    es.onopen = function () {
      statusDot.classList.remove('offline');
      statusDot.classList.add('online');
    };
    es.addEventListener('update', function (ev) {
      try {
        var snap = JSON.parse(ev.data);
        if (snap.active_conv !== state.activeConvId) {
          state.activeConvId = snap.active_conv || '';
          state.qaStatus = {};
          state.qaCollapsed = {};
          state.qaFocus = null;
        }
        state.snapshot = snap;
        state.qaFocus = (snap.qa_focus && snap.qa_focus.qa_id) ? snap.qa_focus : null;
        applyTopmostUI(snap.topmost);
        applyLayoutUI(snap.layout);
        updateMetricsUI(snap.metrics);
        updateConversations(snap);
        updateClipboardBanner(snap.clipboard);
        renderFeed();
      } catch (e) {}
    });
    es.addEventListener('qa_focus', function (ev) {
      try {
        applyQaFocusUI(JSON.parse(ev.data));
      } catch (e) {}
    });
    es.addEventListener('metrics', function (ev) {
      try {
        updateMetricsUI(JSON.parse(ev.data));
      } catch (e) {}
    });
    es.addEventListener('topmost', function (ev) {
      try {
        var d = JSON.parse(ev.data);
        applyTopmostUI(d.topmost);
      } catch (e) {}
    });
    es.addEventListener('layout', function (ev) {
      try {
        var d = JSON.parse(ev.data);
        applyLayoutUI(d.layout);
      } catch (e) {}
    });
    es.addEventListener('clipboard', function (ev) {
      try {
        updateClipboardBanner(JSON.parse(ev.data));
      } catch (e) {}
    });
    es.addEventListener('shutdown', function () {
      es.close();
      window.close();
    });
    es.onerror = function () {
      statusDot.classList.remove('online');
      statusDot.classList.add('offline');
    };
  }

  connectSSE();
})();
