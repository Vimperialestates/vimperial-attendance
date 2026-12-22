const db = supabase.createClient(APP_CONFIG.SUPABASE_URL, APP_CONFIG.SUPABASE_KEY);
const $ = (id) => document.getElementById(id);
const TZ = "Asia/Kathmandu";

const today = () => new Intl.DateTimeFormat("en-CA", { timeZone: TZ }).format(new Date());
const time = (ts) => ts ? new Date(ts).toLocaleTimeString("en-GB", { timeZone: TZ, hour: "2-digit", minute: "2-digit" }) : "-";
const money = (n) => "Rs " + Number(n).toLocaleString("en-IN", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

function message(text, isError = false) {
  const el = $("msg");
  el.textContent = text;
  el.className = isError ? "msg error" : "msg";
  el.hidden = !text;
  if (text) el.scrollIntoView({ block: "nearest" });
}

// Returns data, or shows the database's message and stops.
async function run(query) {
  const { data, error } = await query;
  if (error) { message(error.message, true); throw error; }
  return data;
}

// Builds table rows with textContent, so stored text can never run as code.
function rows(tbody, list, cells, empty = "Nothing yet") {
  tbody.replaceChildren();
  if (!list.length) {
    const td = tbody.insertRow().insertCell();
    td.colSpan = 12; td.textContent = empty;
    return;
  }
  for (const item of list) {
    const tr = tbody.insertRow();
    for (const value of cells(item)) {
      const td = tr.insertCell();
      if (value instanceof Node) td.append(value); else td.textContent = value ?? "";
    }
  }
}

function button(label, onClick) {
  const b = document.createElement("button");
  b.type = "button"; b.textContent = label; b.className = "small";
  b.addEventListener("click", onClick);
  return b;
}

function showPayslip(p, person) {
  const box = $("slip");
  box.replaceChildren();
  const h = document.createElement("h2");
  h.textContent = "Vimperial Estates - Payslip, " + p.period_label;
  const who = document.createElement("p");
  who.textContent = `${person.full_name}${person.designation ? ", " + person.designation : ""} | ${p.period_start} to ${p.period_end}`;
  const table = document.createElement("table");
  rows(table.createTBody(), [
    ["Working days", p.working_days], ["Present", p.present_days],
    ["Paid leave", p.paid_leave_days], ["Unpaid days", p.unpaid_days],
    ["Basic salary", money(p.basic_salary)], ["Allowances", money(p.allowances)],
    ["Less: unpaid days", money(p.absence_deduction)], ["Bonus", money(p.bonus)],
    ["Less: SSF (employee 11%)", money(p.ssf_employee)], ["Less: income tax", money(p.income_tax)],
    ["Less: other deduction", money(p.other_deduction)], ["NET PAY", money(p.net_pay)],
    ["SSF paid by employer", money(p.ssf_employer)], ["Note", p.note || "-"],
  ], (r) => r);
  const actions = document.createElement("p");
  actions.className = "no-print";
  actions.append(button("Print / save PDF", () => window.print()), button("Close", () => { box.hidden = true; }));
  box.append(h, who, table, actions);
  box.hidden = false;
  box.scrollIntoView();
}

function getLocation() {
  return new Promise((resolve, reject) => {
    if (!navigator.geolocation) return reject(new Error("This browser cannot share location."));
    navigator.geolocation.getCurrentPosition(
      (pos) => resolve(pos.coords),
      (err) => reject(new Error(err.code === 1
        ? "Location is blocked. Allow it for this site in your browser settings."
        : "Could not get your location. Turn on GPS and try again.")),
      { enableHighAccuracy: true, timeout: 20000, maximumAge: 0 });
  });
}
