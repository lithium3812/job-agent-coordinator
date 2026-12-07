// ss-pilot progress board — skeleton.
// Requires config.js (see config.example.js) and the schema in
// ../supabase/schema.sql applied to the Supabase project.

const { supabaseUrl, supabaseAnonKey } = window.SS_CONFIG || {};
const supabase = window.supabase.createClient(supabaseUrl, supabaseAnonKey);

const $ = (id) => document.getElementById(id);

async function refreshSession() {
  const { data: { session } } = await supabase.auth.getSession();
  const loggedIn = Boolean(session);
  $("login-section").classList.toggle("hidden", loggedIn);
  $("board-section").classList.toggle("hidden", !loggedIn);
  if (loggedIn) {
    $("current-user").textContent = session.user.email;
    await loadRecords(session.user);
  }
}

// The pilot has exactly one seeker. If the current user is the seeker,
// records are theirs; if they are an approved agent, RLS returns the
// records of the seeker(s) who approved them. We take the first
// seeker_id present, which is unambiguous at pilot scale.
let currentSeekerId = null;

async function loadRecords(user) {
  const { data, error } = await supabase
    .from("progress_records")
    .select("*")
    .order("updated_at", { ascending: false });
  if (error) {
    $("board-message").textContent = "読み込みに失敗しました: " + error.message;
    return;
  }
  if (data.length > 0) currentSeekerId = data[0].seeker_id;
  else if (await isSeeker(user)) currentSeekerId = user.id;

  const body = $("records-body");
  body.innerHTML = "";
  for (const r of data) {
    const tr = document.createElement("tr");
    for (const key of ["company", "role", "stage", "next_date", "memo"]) {
      const td = document.createElement("td");
      td.textContent = r[key] ?? "";
      tr.appendChild(td);
    }
    const td = document.createElement("td");
    const btn = document.createElement("button");
    btn.type = "button";
    btn.textContent = "編集";
    btn.addEventListener("click", () => fillForm(r));
    td.appendChild(btn);
    tr.appendChild(td);
    body.appendChild(tr);
  }
}

async function isSeeker(user) {
  const { data } = await supabase
    .from("seekers")
    .select("id")
    .eq("id", user.id)
    .maybeSingle();
  return Boolean(data);
}

function fillForm(r) {
  $("record-id").value = r.id;
  $("record-company").value = r.company;
  $("record-role").value = r.role ?? "";
  $("record-stage").value = r.stage;
  $("record-next-date").value = r.next_date ?? "";
  $("record-memo").value = r.memo ?? "";
  $("form-title").textContent = "編集";
  $("form-cancel").classList.remove("hidden");
}

function resetForm() {
  $("record-form").reset();
  $("record-id").value = "";
  $("form-title").textContent = "新規追加";
  $("form-cancel").classList.add("hidden");
}

$("login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const email = $("login-email").value;
  const { error } = await supabase.auth.signInWithOtp({ email });
  $("login-message").textContent = error
    ? "送信に失敗しました: " + error.message
    : "ログインリンクを送信しました。メールを確認してください。";
});

$("logout-button").addEventListener("click", async () => {
  await supabase.auth.signOut();
  await refreshSession();
});

$("form-cancel").addEventListener("click", resetForm);

$("record-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const { data: { user } } = await supabase.auth.getUser();
  const payload = {
    company: $("record-company").value,
    role: $("record-role").value || null,
    stage: $("record-stage").value,
    next_date: $("record-next-date").value || null,
    memo: $("record-memo").value || null,
    updated_by: user.id,
  };
  const id = $("record-id").value;
  let result;
  if (id) {
    result = await supabase.from("progress_records").update(payload).eq("id", id);
  } else {
    if (!currentSeekerId) {
      $("board-message").textContent = "求職者が特定できません。";
      return;
    }
    result = await supabase
      .from("progress_records")
      .insert({ ...payload, seeker_id: currentSeekerId });
  }
  if (result.error) {
    $("board-message").textContent = "保存に失敗しました: " + result.error.message;
    return;
  }
  $("board-message").textContent = "保存しました。";
  resetForm();
  await loadRecords(user);
});

supabase.auth.onAuthStateChange(() => refreshSession());
refreshSession();
