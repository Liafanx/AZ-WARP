// AZ-WARP Web Panel - клиентские скрипты

// ===== Конфигурация Tailwind (выполняется синхронно сразу после tailwind.js) =====
if (typeof tailwind !== 'undefined') {
    tailwind.config = {
        darkMode: 'class',
        theme: {
            extend: {
                colors: {
                    brand: {
                        50: '#ecfdf5', 100: '#d1fae5', 200: '#a7f3d0',
                        300: '#6ee7b7', 400: '#34d399', 500: '#10b981',
                        600: '#059669', 700: '#047857', 800: '#065f46',
                        900: '#064e3b', 950: '#022c22',
                    },
                    surface: {
                        50: '#f0fdf4', 900: '#0a1410', 950: '#050a08',
                    }
                },
                fontFamily: {
                    sans: ['Inter', 'system-ui', '-apple-system', 'sans-serif'],
                    mono: ['"JetBrains Mono"', 'Consolas', 'Monaco', 'monospace'],
                }
            }
        }
    };
}

// ===== Проверка успешности операции HTMX (204 + X-Warper-Ok) =====

function warperRequestOk(evt) {
    if (!evt || !evt.detail || !evt.detail.successful) {
        return false;
    }
    const xhr = evt.detail.xhr;
    if (!xhr) {
        return false;
    }
    const flag = xhr.getResponseHeader('X-Warper-Ok');
    if (flag !== null) {
        return flag === '1';
    }
    return xhr.status >= 200 && xhr.status < 300;
}

// ===== Toast =====

function showToast(message, category) {
    category = category || 'info';
    const container = document.getElementById('toast-container');
    if (!container) {
        console.warn('toast container not found, falling back to console:', message);
        return;
    }

    const colors = {
        success: 'bg-emerald-700 border-emerald-400',
        error:   'bg-red-700 border-red-400',
        warning: 'bg-amber-700 border-amber-400',
        info:    'bg-slate-700 border-slate-400',
    };
    const icons = { success: '✓', error: '✕', warning: '!', info: 'ℹ' };

    const toast = document.createElement('div');
    toast.setAttribute('role', category === 'error' ? 'alert' : 'status');
    toast.className = (colors[category] || colors.info) +
        ' pointer-events-auto text-white px-4 py-3 rounded-lg shadow-2xl border-l-4 flex items-start gap-3 ' +
        'w-full sm:w-auto sm:min-w-[280px] max-w-md transform transition-all duration-300 translate-x-full opacity-0';

    const iconSpan = document.createElement('span');
    iconSpan.setAttribute('aria-hidden', 'true');
    iconSpan.className = 'text-xl font-bold flex-shrink-0';
    iconSpan.textContent = icons[category] || icons.info;

    const msgSpan = document.createElement('span');
    msgSpan.className = 'flex-1 text-sm leading-snug break-words';
    msgSpan.textContent = message;

    const closeBtn = document.createElement('button');
    closeBtn.type = 'button';
    closeBtn.setAttribute('aria-label', 'Закрыть уведомление');
    closeBtn.className = 'text-white/80 hover:text-white flex-shrink-0 text-lg leading-none px-1';
    closeBtn.textContent = '×';
    closeBtn.onclick = function() { toast.remove(); };

    toast.appendChild(iconSpan);
    toast.appendChild(msgSpan);
    toast.appendChild(closeBtn);
    container.appendChild(toast);

    requestAnimationFrame(function() {
        toast.classList.remove('translate-x-full', 'opacity-0');
    });

    setTimeout(function() {
        toast.classList.add('translate-x-full', 'opacity-0');
        setTimeout(function() { toast.remove(); }, 300);
    }, 4500);
}

// ===== Модальные окна с focus trap, inert-фоном и возвратом фокуса =====

const _openModalStack = [];
const _modalTriggers = Object.create(null);

function _getFocusableElements(root) {
    if (!root) return [];
    const selector = [
        'a[href]',
        'button:not([disabled])',
        'input:not([disabled]):not([type="hidden"])',
        'select:not([disabled])',
        'textarea:not([disabled])',
        '[tabindex]:not([tabindex="-1"])',
    ].join(',');
    return Array.prototype.filter.call(root.querySelectorAll(selector), function(el) {
        if (el.offsetParent === null && getComputedStyle(el).position !== 'fixed') {
            return false;
        }
        return !el.closest('.hidden');
    });
}

function _setBackgroundInert(isInert) {
    const shell = document.querySelector('.app-shell');
    if (shell) {
        // Нельзя вешать inert на .app-shell, если внутри него осталась открытая модалка
        const modalInsideShell = _openModalStack.some(function(mid) {
            const el = document.getElementById(mid);
            return el && shell.contains(el);
        });
        const applyInert = !!isInert && !modalInsideShell;
        shell.inert = applyInert;
        if (applyInert) {
            shell.setAttribute('aria-hidden', 'true');
        } else {
            shell.removeAttribute('aria-hidden');
        }
    }
    document.body.style.overflow = isInert ? 'hidden' : '';
}

function _focusModal(modal) {
    if (!modal) return;
    const focusables = _getFocusableElements(modal);
    if (focusables.length > 0) {
        focusables[0].focus();
        return;
    }
    if (!modal.hasAttribute('tabindex')) {
        modal.setAttribute('tabindex', '-1');
    }
    modal.focus();
}

function openModal(id) {
    const modal = document.getElementById(id);
    if (!modal) return;

    // Переносим модалку в document.body перед #toast-container:
    // 1) .app-shell.inert блокирует ТОЛЬКО фон, а не саму модалку;
    // 2) тосты всегда рисуются поверх открытых модалок.
    const toastContainer = document.getElementById('toast-container');
    if (toastContainer && toastContainer.parentElement === document.body) {
        if (modal.parentElement !== document.body || modal.nextElementSibling !== toastContainer) {
            document.body.insertBefore(modal, toastContainer);
        }
    } else if (modal.parentElement !== document.body) {
        document.body.appendChild(modal);
    }

    const existingIdx = _openModalStack.indexOf(id);
    if (existingIdx === -1) {
        _modalTriggers[id] = document.activeElement instanceof HTMLElement ? document.activeElement : null;
        _openModalStack.push(id);
    }

    modal.inert = false;
    modal.removeAttribute('aria-hidden');
    modal.setAttribute('role', 'dialog');
    modal.setAttribute('aria-modal', 'true');
    modal.classList.remove('hidden');
    modal.classList.add('flex');
    _setBackgroundInert(true);

    requestAnimationFrame(function() {
        _focusModal(modal);
    });
}

function closeModal(id) {
    const modal = document.getElementById(id);
    if (modal) {
        modal.classList.add('hidden');
        modal.classList.remove('flex');
    }

    const idx = _openModalStack.indexOf(id);
    if (idx !== -1) {
        _openModalStack.splice(idx, 1);
    }

    if (_openModalStack.length === 0) {
        _setBackgroundInert(false);
        const trigger = _modalTriggers[id];
        delete _modalTriggers[id];
        if (trigger && document.contains(trigger) && typeof trigger.focus === 'function') {
            trigger.focus();
        }
    } else {
        delete _modalTriggers[id];
        const topModal = document.getElementById(_openModalStack[_openModalStack.length - 1]);
        _focusModal(topModal);
    }
}

// ===== Sidebar mobile =====

function toggleSidebar(forceOpen) {
    const sidebar = document.getElementById('sidebar');
    const backdrop = document.getElementById('sidebar-backdrop');
    const trigger = document.getElementById('menu-trigger');
    if (!sidebar || !backdrop) return;

    const currentlyClosed = sidebar.classList.contains('-translate-x-full');
    const shouldOpen = typeof forceOpen === 'boolean' ? forceOpen : currentlyClosed;

    sidebar.classList.toggle('-translate-x-full', !shouldOpen);
    backdrop.classList.toggle('hidden', !shouldOpen);
    if (trigger) {
        trigger.setAttribute('aria-expanded', shouldOpen ? 'true' : 'false');
    }
}

// ===== Помощники проверки текстовых списков =====

function _hasActiveListLines(text) {
    const lines = String(text || '').split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
        const trimmed = lines[i].trim();
        if (trimmed && !trimmed.startsWith('#')) {
            return true;
        }
    }
    return false;
}

function _setTextareaLoadState(ta, ok, errorMessage) {
    if (!ta) return;
    const form = ta.closest('form');
    const submitBtn = form ? form.querySelector('button[type="submit"]') : null;
    const errId = ta.id ? (ta.id + '-load-error') : '';
    let banner = errId ? document.getElementById(errId) : null;

    if (ok) {
        ta.dataset.loadFailed = '0';
        ta.dataset.hadContent = _hasActiveListLines(ta.value) ? '1' : '0';
        if (submitBtn) submitBtn.disabled = false;
        if (banner) banner.remove();
        return;
    }

    ta.dataset.loadFailed = '1';
    if (submitBtn) submitBtn.disabled = true;
    if (!banner && errId && ta.parentNode) {
        banner = document.createElement('div');
        banner.id = errId;
        banner.setAttribute('role', 'alert');
        banner.className = 'mb-3 p-3 rounded-lg border border-red-700/60 bg-red-900/30 text-red-200 text-xs';
        ta.parentNode.insertBefore(banner, ta);
    }
    if (banner) {
        banner.textContent = 'Не удалось загрузить текущий файл (' + (errorMessage || 'ошибка чтения') +
            '). Сохранение отключено, чтобы не перезаписать список пустыми данными — нажмите «Перечитать».';
    }
}

// ===== Обработчики после загрузки DOM =====

let _handlersInitialized = false;

function initEventHandlers() {
    if (_handlersInitialized) return;
    if (!document.body) {
        setTimeout(initEventHandlers, 50);
        return;
    }
    _handlersInitialized = true;

    // Toast через HX-Trigger
    document.body.addEventListener('showToast', function(evt) {
        const detail = evt.detail || {};
        const message = detail.message || (detail.value && detail.value.message) || 'Готово';
        const category = detail.category || (detail.value && detail.value.category) || 'info';
        showToast(message, category);
    });

    // Smart reload — если на странице есть HTMX-фрагмент с этим триггером,
    // он сам обновится. Иначе перезагружаем страницу через 800мс.
    function smartReload(targetId) {
        const selectors = [
            '[hx-trigger*="' + targetId + ' from:body"]',
            '[hx-trigger*="' + targetId + '"]'
        ];
        for (let i = 0; i < selectors.length; i++) {
            if (document.querySelector(selectors[i])) {
                return;
            }
        }
        setTimeout(function() { window.location.reload(); }, 800);
    }

    document.body.addEventListener('refreshAll', function() { smartReload('refreshAll'); });
    document.body.addEventListener('refreshSettings', function() { smartReload('refreshSettings'); });
    document.body.addEventListener('refreshSingbox', function() { smartReload('refreshSingbox'); });
    document.body.addEventListener('refreshDomains', function() { smartReload('refreshDomains'); });
    document.body.addEventListener('refreshIpRanges', function() { smartReload('refreshIpRanges'); });
    document.body.addEventListener('refreshExits', function() { smartReload('refreshExits'); });

    // Редирект с задержкой
    document.body.addEventListener('redirectAfter', function(evt) {
        const detail = evt.detail || {};
        const url = detail.url || (detail.value && detail.value.url) || '/';
        const delay = detail.delay || (detail.value && detail.value.delay) || 1000;
        setTimeout(function() {
            window.location.href = url;
        }, delay);
    });

    // Подтверждение через data-confirm + защита от случайной очистки текстовых списков
    document.body.addEventListener('htmx:confirm', function(evt) {
        const elt = evt.detail.elt;
        if (elt && elt.tagName === 'FORM') {
            const ta = elt.querySelector('textarea[data-guard-empty="1"], textarea[data-load-from]');
            if (ta) {
                if (ta.dataset.loadFailed === '1') {
                    evt.preventDefault();
                    showToast('Сначала перечитайте список перед сохранением', 'error');
                    return;
                }
                if (ta.dataset.hadContent === '1' && !_hasActiveListLines(ta.value)) {
                    evt.preventDefault();
                    if (window.confirm('Список пуст. Очистить его полностью?')) {
                        evt.detail.issueRequest(true);
                    }
                    return;
                }
            }
        }
        const txt = elt && elt.getAttribute && elt.getAttribute('data-confirm');
        if (txt) {
            evt.preventDefault();
            if (window.confirm(txt)) {
                evt.detail.issueRequest(true);
            }
        }
    });

    // После успешного сохранения текстового списка обновляем признак hadContent
    document.body.addEventListener('htmx:afterRequest', function(evt) {
        const elt = evt.detail && evt.detail.elt;
        if (elt && elt.tagName === 'FORM' && warperRequestOk(evt)) {
            const ta = elt.querySelector('textarea[data-guard-empty="1"], textarea[data-load-from]');
            if (ta) {
                ta.dataset.hadContent = _hasActiveListLines(ta.value) ? '1' : '0';
            }
        }
    });

    // Закрытие модалок по фону (только сам контейнер модалки, не вложенный контент)
    document.body.addEventListener('click', function(e) {
        const t = e.target;
        if (t && t.classList && t.classList.contains('modal-backdrop')) {
            const modal = t.parentElement;
            if (modal && modal.id && _openModalStack.indexOf(modal.id) !== -1) {
                closeModal(modal.id);
            }
        }
    });

    // Клавиатура: Escape закрывает верхнюю модалку (или мобильное меню), Tab удерживает фокус внутри модалки
    document.addEventListener('keydown', function(e) {
        if (e.key === 'Escape') {
            if (_openModalStack.length > 0) {
                e.preventDefault();
                closeModal(_openModalStack[_openModalStack.length - 1]);
                return;
            }
            const sidebar = document.getElementById('sidebar');
            if (sidebar && !sidebar.classList.contains('-translate-x-full') && window.innerWidth < 1024) {
                toggleSidebar(false);
            }
            return;
        }

        if (e.key === 'Tab' && _openModalStack.length > 0) {
            const topId = _openModalStack[_openModalStack.length - 1];
            const modal = document.getElementById(topId);
            if (!modal) return;
            const focusables = _getFocusableElements(modal);
            if (focusables.length === 0) {
                e.preventDefault();
                return;
            }
            const first = focusables[0];
            const last = focusables[focusables.length - 1];
            if (e.shiftKey) {
                if (document.activeElement === first || !modal.contains(document.activeElement)) {
                    e.preventDefault();
                    last.focus();
                }
            } else {
                if (document.activeElement === last || !modal.contains(document.activeElement)) {
                    e.preventDefault();
                    first.focus();
                }
            }
        }
    });

    // Глобальный индикатор загрузки
    document.body.addEventListener('htmx:beforeRequest', function() {
        const l = document.getElementById('global-loader');
        if (l) l.classList.add('htmx-request');
    });
    document.body.addEventListener('htmx:afterRequest', function() {
        const l = document.getElementById('global-loader');
        if (l) l.classList.remove('htmx-request');
    });

    // ===== Сохранение позиции скролла и перенос фокуса внутрь обновлённой модалки =====
    let savedScrollPositions = {};

    document.body.addEventListener('htmx:beforeSwap', function(evt) {
        const target = evt.detail.target;
        if (target && target.id) {
            savedScrollPositions[target.id] = {
                outer: target.scrollTop,
                inner: {}
            };
            const scrollables = target.querySelectorAll('.scroll-thin, [class*="overflow-y-auto"]');
            scrollables.forEach(function(el) {
                if (el.id) {
                    savedScrollPositions[target.id].inner[el.id] = el.scrollTop;
                }
            });
        }
    });

    document.body.addEventListener('htmx:afterSwap', function(evt) {
        const target = evt.detail.target;
        if (target && target.id && savedScrollPositions[target.id]) {
            const saved = savedScrollPositions[target.id];
            target.scrollTop = saved.outer;
            Object.keys(saved.inner).forEach(function(innerId) {
                const el = document.getElementById(innerId);
                if (el) el.scrollTop = saved.inner[innerId];
            });
            delete savedScrollPositions[target.id];
        }
        // Если контент загрузился в активную модалку и фокус потерялся — вернуть внутрь модалки
        if (_openModalStack.length > 0 && target) {
            const topModal = document.getElementById(_openModalStack[_openModalStack.length - 1]);
            if (topModal && topModal.contains(target) && !topModal.contains(document.activeElement)) {
                _focusModal(topModal);
            }
        }
    });

    // Сетевые ошибки
    document.body.addEventListener('htmx:responseError', function(evt) {
        const status = evt.detail && evt.detail.xhr && evt.detail.xhr.status;
        let msg = 'Ошибка сервера';
        if (status === 502 || status === 504) {
            msg = 'Операция выполняется дольше обычного. Обновите страницу через 5-10 сек.';
        } else if (status) {
            msg = 'Ошибка сервера: ' + status;
        }
        showToast(msg, 'error');
    });
    document.body.addEventListener('htmx:sendError', function() {
        showToast('Не удалось связаться с сервером', 'error');
    });
    document.body.addEventListener('htmx:timeout', function() {
        showToast('Превышено время ожидания. Обновите страницу.', 'warning');
        setTimeout(function() { window.location.reload(); }, 2500);
    });
}

if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initEventHandlers);
} else {
    initEventHandlers();
}

// ===== Загрузка контента в textarea =====

function reloadTextarea(textareaId, url) {
    const ta = document.getElementById(textareaId);
    if (!ta) return;

    const button = document.querySelector('button[onclick*="' + textareaId + '"]');
    const spinner = button ? button.querySelector('.reload-spinner') : null;
    if (spinner) spinner.classList.remove('hidden');
    if (button) button.disabled = true;

    fetch(url, {
        method: 'GET',
        credentials: 'same-origin',
        headers: {
            'Accept': 'text/plain',
            'Cache-Control': 'no-cache',
        },
    })
    .then(function(response) {
        if (!response.ok) {
            return response.text().then(function(txt) {
                throw new Error(txt || ('HTTP ' + response.status));
            });
        }
        return response.text();
    })
    .then(function(text) {
        ta.value = text;
        _setTextareaLoadState(ta, true);
        showToast('Список перечитан', 'success');
    })
    .catch(function(err) {
        _setTextareaLoadState(ta, false, err.message);
        showToast('Ошибка загрузки: ' + err.message, 'error');
    })
    .finally(function() {
        if (spinner) spinner.classList.add('hidden');
        if (button) button.disabled = false;
    });
}

function autoLoadTextareas() {
    const textareas = document.querySelectorAll('textarea[data-load-from]');
    textareas.forEach(function(ta) {
        const url = ta.getAttribute('data-load-from');
        if (!url) return;
        fetch(url, {
            method: 'GET',
            credentials: 'same-origin',
            headers: {
                'Accept': 'text/plain',
                'Cache-Control': 'no-cache',
            },
        })
        .then(function(response) {
            if (response.ok) return response.text();
            return response.text().then(function(txt) {
                throw new Error(txt || ('HTTP ' + response.status));
            });
        })
        .then(function(text) {
            ta.value = text;
            _setTextareaLoadState(ta, true);
        })
        .catch(function(err) {
            console.warn('Ошибка автозагрузки', url, err);
            _setTextareaLoadState(ta, false, err.message);
        });
    });
}

if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', autoLoadTextareas);
} else {
    autoLoadTextareas();
}
