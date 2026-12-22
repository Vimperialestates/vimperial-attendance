let people = [];
const nameOf = (id) => people.find((p) => p.id === id)?.full_name ?? "?";
const form = (id, handler) => $(id).addEventListener("submit", async (event) => {
  event.preventDefault();
  message("");
  await handler(event.target.elements, event.target);
});

async function start() {
  const { data: { session } } = await db.auth.getSession();
  if (!session) return location.replace("index.html");
  const me = await run(db.from("employees").select("role").eq("id", session.user.id).single());
  // Hiding the page is cosmetic; the database rules are what protect the data.
  if (me.role !== "admin") return location.replace("index.html");
  $("admin").hidden = false;

  const s = await run(db.from("office_settings").select("*").single());
  const f = $("settings").elements;
  for (const k of ["latitude", "longitude", "radius_m", "max_accuracy_m", "grace_minutes"]) f[k].value = s[k];
  f.shift_start.value = s.shift_start.slice(0, 5);
  f.weekly_off.value = s.weekly_off.join(",");
  f.allowed_ips.value = s.allowed_ips.join(", ");

  const range = $("filter").elements;
  range.from.value = range.to.value = today();
  await loadPeople();
  await Promise.all([loadAttendance(), loadLeave(), loadSlips()]);
}

async function loadPeople() {
  people = await run(db.from("employees").select("*").order("full_name"));
  rows($("employees"), people, (p) => [p.full_name, p.email, money(p.basic_salary), p.is_active ? "Yes" : "No",
    button("Edit", () => editPerson(p))]);
  for (const select of document.querySelectorAll("select.people")) {
    select.replaceChildren(...people.filter((p) => p.is_active).map((p) => new Option(p.full_name, p.id)));
  }
}

function editPerson(p) {
  const el = $("employee");
  el.hidden = false;
  for (const input of el.querySelectorAll("input")) {
    if (input.type === "checkbox") input.checked = p[input.name];
    else input.value = p[input.name] ?? "";
  }
  el.scrollIntoView();
}

form("employee", async (f, el) => {
  await run(db.from("employees").update({
    full_name: f.full_name.value, designation: f.designation.value || null,
    basic_salary: f.basic_salary.value, allowances: f.allowances.value, joined_on: f.joined_on.value,
    ssf_enrolled: f.ssf_enrolled.checked, female_rebate: f.female_rebate.checked, is_active: f.is_active.checked,
  }).eq("id", f.id.value));
  el.hidden = true;
  message("Employee saved.");
  await loadPeople();
});

$("here").addEventListener("click", async () => {
  try {
    message("Getting location...");
    const c = await getLocation();
    const f = $("settings").elements;
    f.latitude.value = c.latitude; f.longitude.value = c.longitude;
    message(`Location filled in (accurate to ${Math.round(c.accuracy)} m). Press Save rules.`);
  } catch (e) { message(e.message, true); }
});

const list = (text) => text.split(",").map((x) => x.trim()).filter(Boolean);

form("settings", async (f) => {
  await run(db.from("office_settings").update({
    latitude: f.latitude.value, longitude: f.longitude.value, radius_m: f.radius_m.value,
    max_accuracy_m: f.max_accuracy_m.value, shift_start: f.shift_start.value, grace_minutes: f.grace_minutes.value,
    weekly_off: list(f.weekly_off.value).map(Number), allowed_ips: list(f.allowed_ips.value),
  }).eq("id", 1));
  message("Office rules saved.");
});

async function loadAttendance() {
  const f = $("filter").elements;
  const data = await run(db.from("attendance").select("*").gte("work_date", f.from.value)
    .lte("work_date", f.to.value).order("work_date", { ascending: false }).limit(1000));
  rows($("attendance"), data, (a) => [a.work_date, nameOf(a.employee_id), time(a.check_in_at), time(a.check_out_at),
    a.late_minutes, a.check_in_distance == null ? "-" : Math.round(a.check_in_distance), a.check_in_ip, a.admin_note]);
}
form("filter", loadAttendance);

form("manual", async (f, el) => {
  await run(db.rpc("admin_set_attendance", { p_employee: f.employee.value, p_date: f.date.value,
    p_in: f.in.value, p_out: f.out.value || null, p_note: f.note.value }));
  el.reset(); message("Entry saved.");
  await loadAttendance();
});

async function loadLeave() {
  const leaves = await run(db.from("leaves").select("*").order("leave_date", { ascending: false }).limit(100));
  rows($("leaves"), leaves, (l) => [l.leave_date, nameOf(l.employee_id), l.is_paid ? "Paid" : "Unpaid",
    button("Remove", async () => {
      await run(db.from("leaves").delete().eq("employee_id", l.employee_id).eq("leave_date", l.leave_date));
      await loadLeave();
    })]);
  const holidays = await run(db.from("holidays").select("*").order("holiday_date", { ascending: false }).limit(100));
  rows($("holidays"), holidays, (h) => [h.holiday_date, h.name, button("Remove", async () => {
    await run(db.from("holidays").delete().eq("holiday_date", h.holiday_date));
    await loadLeave();
  })]);
}

form("leave", async (f) => {
  await run(db.from("leaves").upsert({ employee_id: f.employee.value, leave_date: f.date.value,
    is_paid: f.paid.checked, reason: f.reason.value }));
  message("Leave saved.");
  await loadLeave();
});

form("holiday", async (f, el) => {
  await run(db.from("holidays").upsert({ holiday_date: f.date.value, name: f.name.value }));
  el.reset();
  await loadLeave();
});

async function loadSlips() {
  const data = await run(db.from("payslips").select("*").order("period_start", { ascending: false }).limit(200));
  rows($("slips"), data, (p) => {
    const draft = p.status === "draft";
    const input = (value) => {
      if (!draft) return money(value);
      const i = document.createElement("input");
      i.type = "number"; i.step = "0.01"; i.min = "0"; i.value = value; i.className = "narrow";
      return i;
    };
    const bonus = input(p.bonus), other = input(p.other_deduction), tax = input(p.income_tax);
    const actions = document.createElement("span");
    actions.append(button("View", () => showPayslip(p, people.find((x) => x.id === p.employee_id))));
    if (draft) {
      const save = async (status) => {
        await run(db.from("payslips").update({ bonus: bonus.value || 0, other_deduction: other.value || 0,
          income_tax: tax.value || 0, status }).eq("id", p.id));
        message(status === "published" ? "Published." : "Draft saved.");
        await loadSlips();
      };
      actions.append(button("Save", () => save("draft")),
        button("Publish", () => confirm("Publish? It cannot be edited afterwards.") && save("published")));
    }
    return [p.period_label, nameOf(p.employee_id), p.unpaid_days, p.missing_checkouts, bonus, other, tax,
      money(p.net_pay), p.status, actions];
  });
}

form("payroll", async (f) => {
  const n = await run(db.rpc("generate_payslips", { p_label: f.label.value, p_start: f.start.value, p_end: f.end.value }));
  message(`${n} draft payslip(s) ready.`);
  await loadSlips();
});

start();
