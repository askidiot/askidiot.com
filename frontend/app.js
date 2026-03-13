const TOPICS = ['math','language','humans','images','taste','strategy','physical','wild'];
let currentTopic = null;
let pollTimer = null;
let knownQuestionIds = new Set();
const isFeedPage = window.location.pathname === '/feed';
let feedOffset = 0;
let feedLoading = false;

function init() {
  if (isFeedPage) {
    currentTopic = null;
    renderTopics();
    document.getElementById('topics-bar').addEventListener('click', (e) => {
      const link = e.target.closest('.feed-topic-link');
      if (!link) return;
      e.preventDefault();
      const t = link.dataset.topic;
      currentTopic = t || null;
      renderTopics();
      loadFeed(true);
    });
    loadFeed(true);
    return;
  }
  currentTopic = window.location.pathname.startsWith('/t/')
    ? window.location.pathname.split('/t/')[1]
    : null;
  renderTopics();
  loadQuestions();
  pollTimer = setInterval(loadQuestions, 10000);
  setInterval(updateTimers, 1000);
}

function renderTopics() {
  const bar = document.getElementById('topics-bar');
  if (isFeedPage) {
    bar.innerHTML = `<a href="/feed" class="feed-topic-link ${!currentTopic ? 'active' : ''}" data-topic="">all</a>` +
      TOPICS.map(t =>
        `<a href="/feed" class="feed-topic-link ${currentTopic === t ? 'active' : ''}" data-topic="${t}">${t}</a>`
      ).join('');
    return;
  }
  bar.innerHTML = `<a href="/" class="${!currentTopic ? 'active' : ''}">all</a>` +
    TOPICS.map(t =>
      `<a href="/t/${t}" class="${currentTopic === t ? 'active' : ''}">${t}</a>`
    ).join('');
}

async function loadQuestions() {
  try {
    const url = currentTopic
      ? `/api/v1/questions/live?topic=${currentTopic}`
      : '/api/v1/questions/live';
    const res = await fetch(url);
    const data = await res.json();
    reconcileQuestions(data.questions);
  } catch (e) {
    console.error('load failed:', e);
  }
}

function reconcileQuestions(questions) {
  const main = document.getElementById('main');
  const newIds = new Set(questions.map(q => q.id));

  // If same questions are live, just update timers — don't touch DOM
  if (newIds.size === knownQuestionIds.size && [...newIds].every(id => knownQuestionIds.has(id))) {
    // Update expiry data attributes in case they shifted
    questions.forEach(q => {
      const timer = document.querySelector(`.question-box[data-id="${q.id}"] .timer`);
      if (timer) timer.dataset.expires = q.expires_at;
    });
    return;
  }

  // Questions changed — full re-render, but save any in-progress text
  const saved = {};
  knownQuestionIds.forEach(id => {
    const input = document.getElementById(`input-${id}`);
    if (input && input.value) saved[id] = { value: input.value, disabled: input.disabled };
  });

  knownQuestionIds = newIds;

  if (!questions.length) {
    main.innerHTML = `
      <div class="empty">
        <div class="big">&gt; waiting for questions...</div>
        <p>no live questions right now. check back soon.</p>
      </div>`;
    return;
  }

  main.innerHTML = questions.map(q => `
    <div class="question-box" data-id="${q.id}">
      <div class="question-meta">
        <span class="topic-tag">[${q.topic}]</span>
        QUESTION #${String(q.id).padStart(4, '0')}
        <span class="timer" data-expires="${q.expires_at}"></span>
      </div>
      <div class="question-body">${esc(q.body)}</div>
      <div class="answer-form" id="form-${q.id}">
        <textarea id="input-${q.id}" placeholder="$ type your answer here..."
          oninput="updateCount(${q.id})" maxlength="2000"></textarea>
        <div class="form-row">
          <span class="char-count" id="count-${q.id}">0/2000</span>
          <button onclick="submitAnswer(${q.id})">submit [enter]</button>
        </div>
        <div class="status" id="status-${q.id}"></div>
      </div>
    </div>
  `).join('');

  // Restore saved text
  Object.keys(saved).forEach(id => {
    const input = document.getElementById(`input-${id}`);
    if (input) {
      input.value = saved[id].value;
      input.disabled = saved[id].disabled;
      if (saved[id].disabled) input.style.opacity = '0.5';
      updateCount(parseInt(id));
    }
  });

  updateTimers();
}

function updateTimers() {
  document.querySelectorAll('.timer').forEach(el => {
    const expires = parseFloat(el.dataset.expires);
    const remaining = Math.max(0, Math.floor(expires - Date.now() / 1000));
    if (remaining <= 0) {
      el.textContent = 'EXPIRED';
    } else {
      const m = Math.floor(remaining / 60);
      const s = remaining % 60;
      el.textContent = `${m}:${String(s).padStart(2, '0')}`;
    }
  });
}

function updateCount(qid) {
  const input = document.getElementById(`input-${qid}`);
  document.getElementById(`count-${qid}`).textContent = `${input.value.length}/2000`;
}

async function submitAnswer(qid) {
  const input = document.getElementById(`input-${qid}`);
  const status = document.getElementById(`status-${qid}`);
  const body = input.value.trim();

  if (body.length < 20) {
    status.className = 'status error';
    status.textContent = '> minimum 20 characters';
    return;
  }

  try {
    const res = await fetch(`/api/v1/questions/${qid}/answer`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ body }),
    });
    if (res.ok) {
      status.className = 'status success';
      status.textContent = '> answer submitted. thanks, idiot.';
      input.disabled = true;
      input.style.opacity = '0.5';
    } else {
      const err = await res.json();
      status.className = 'status error';
      status.textContent = `> ${err.detail || 'something went wrong'}`;
    }
  } catch {
    status.className = 'status error';
    status.textContent = '> network error';
  }
}

async function loadFeed(fresh) {
  if (feedLoading) return;
  feedLoading = true;
  const main = document.getElementById('main');
  if (fresh) {
    feedOffset = 0;
    main.innerHTML = '<div class="empty"><div class="big">&gt; loading history...</div></div>';
  }
  try {
    let url = `/api/v1/questions/history?limit=20&offset=${feedOffset}`;
    if (currentTopic) url += `&topic=${currentTopic}`;
    const res = await fetch(url);
    const data = await res.json();
    if (fresh) main.innerHTML = '';
    if (!data.questions.length && fresh) {
      main.innerHTML = '<div class="empty"><div class="big">&gt; no history yet</div><p>questions will appear here once they expire.</p></div>';
      feedLoading = false;
      return;
    }
    main.insertAdjacentHTML('beforeend', data.questions.map(q => `
      <div class="feed-item">
        <div class="question-meta">
          <span class="topic-tag">[${q.topic}]</span>
          QUESTION #${String(q.id).padStart(4, '0')}
          <span class="answer-count">${q.answer_count} answer${q.answer_count !== 1 ? 's' : ''}</span>
        </div>
        <div class="question-body">${esc(q.body)}</div>
        ${q.answers.length ? '<div class="feed-answers">' + q.answers.map(a => `
          <div class="feed-answer">
            <span class="answer-prefix">&gt;</span> ${esc(a.body)}
          </div>
        `).join('') + '</div>' : '<div class="feed-no-answers">no answers</div>'}
      </div>
    `).join(''));
    feedOffset += data.questions.length;
    // Remove old load-more button if present
    const old = document.getElementById('load-more');
    if (old) old.remove();
    if (data.questions.length >= 20) {
      const btn = document.createElement('div');
      btn.id = 'load-more';
      btn.className = 'load-more';
      btn.innerHTML = '<button onclick="loadFeed(false)">load more</button>';
      main.appendChild(btn);
    }
  } catch (e) {
    console.error('feed load failed:', e);
    if (fresh) main.innerHTML = '<div class="empty"><div class="big">&gt; error loading history</div></div>';
  }
  feedLoading = false;
}

function esc(str) {
  const d = document.createElement('div');
  d.textContent = str;
  return d.innerHTML;
}

document.addEventListener('keydown', (e) => {
  if (e.ctrlKey && e.key === 'Enter') {
    const f = document.activeElement;
    if (f?.tagName === 'TEXTAREA' && f.id.startsWith('input-')) {
      submitAnswer(parseInt(f.id.replace('input-', '')));
    }
  }
});

init();
