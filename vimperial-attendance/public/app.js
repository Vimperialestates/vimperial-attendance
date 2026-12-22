let me = null;

async function load() {
  const { data: { session } } = await db.auth.getSession();
  $("login").hidden = !!session;
  $("app").hidden = !session;
  if (!session) return;

  const uid = session.user.id;
  me = await run(db.from("employees").select("*").eq("id", uid).single());
  $("who").textContent = me.full_name;
  $("adminLink").hidden = me.role !== "admin";

  const history = await run(db.from("attendance").select("*").eq("employee_id", uid)
    .order("work_date", { ascending: false }).limit(31));
  const now = history.find((a) => a.work_date === today());
  $("status").textContent = !now ? "Not checked in yet."
    : now.check_out_at ? `Done: ${time(now.check_in_at)} to ${time(now.check_out_at)}.`
    : `Checked in at ${time(now.check_in_at)}.`;
  $("checkIn").disabled = !!now;
  $("checkOut").disabled = !now || !!now.check_out_at;
  rows($("history"), history, (a) => [a.work_date, time(a.check_in_at), time(a.check_out_at), a.late_minutes]);

  const slips = await run(db.from("payslips").select("*").eq("employee_id", uid)
    .eq("status", "published").order("period_start", { ascending: false }));
  rows($("payslips"), slips, (p) => [p.period_label, money(p.net_pay), button("View", () => showPayslip(p, me))]);
}

async function mark(action) {
  $("checkIn").disabled = $("checkOut").disabled = true;
  message("Getting your location...");
  try {
    const c = await getLocation();
    await run(db.rpc("mark_attendance", { p_action: action, p_lat: c.latitude, p_lng: c.longitude, p_accuracy: c.accuracy }));
    message(action === "in" ? "Checked in." : "Checked out.");
  } catch (e) {
    message(e.message, true);
  }
  await load();
}

$("checkIn").addEventListener("click", () => mark("in"));
$("checkOut").addEventListener("click", () => mark("out"));

$("login").addEventListener("submit", async (event) => {
  event.preventDefault();
  const f = event.target;
  await run(db.auth.signInWithPassword({ email: f.email.value, password: f.password.value }));
  f.reset(); message("");
  await load();
});

$("password").addEventListener("submit", async (event) => {
  event.preventDefault();
  await run(db.auth.updateUser({ password: event.target.password.value }));
  event.target.reset();
  message("Password changed.");
});

$("signOut").addEventListener("click", async () => { await db.auth.signOut(); location.reload(); });

load();
