// The public API already computes medians per configuration. Keep each row intact:
// combining medians (even weighted by sessions) would not recover the median FPS.
(function () {
  "use strict";
  const { translator, number } = window.steamacList;
  const { text } = translator({
    mac: ["Mac configuration", "Configuración del Mac", "Конфигурация Mac", "Mac 配置"],
    engine: ["Graphics engine", "Motor gráfico", "Движок", "图形引擎"],
    vm: ["VM", "MV", "ВМ", "虚拟机"],
    fps: ["Median FPS", "Mediana de FPS", "Медиана FPS", "FPS 中位数"],
    low: ["1% low", "1% low", "1% low", "1% 低帧率"],
    sessions: ["Sessions", "Sesiones", "Сеансы", "会话"],
    installs: ["Installs", "Instalaciones", "Установки", "安装数"],
    missing: ["No two engines have FPS data for the same chip, RAM and launch options yet.", "Aún no hay datos de FPS de dos motores con el mismo chip, RAM y opciones de lanzamiento.", "Пока нет замеров FPS для двух движков на одном чипе с одинаковыми ОЗУ и параметрами запуска.", "暂无两种引擎在相同芯片、内存和启动参数下的帧率数据。"],
    note: [
      "Medians of session averages and 1% lows, measured at the guest display. Counts include sessions without FPS. Small samples, different resolutions and game settings can skew results.",
      "Medianas de los FPS medios y del 1% low por sesión, medidas en la pantalla de la máquina virtual. Los recuentos incluyen sesiones sin FPS. Las muestras pequeñas, la resolución y los ajustes del juego pueden sesgar los resultados.",
      "Медианы среднего FPS и 1% low по сеансам. Измеряем вывод кадров в ВМ. В счётчики входят и сеансы без замеров. На результат влияют размер выборки, разрешение и настройки игры.",
      "取各会话平均帧率和 1% 低帧率的中位数，在虚拟机显示输出端测量。计数包含未测得帧率的会话。样本量小、分辨率和游戏设置不同都会影响结果。",
    ],
  });
  const drivers = { kosmickrisp: "KosmicKrisp", moltenvk: "MoltenVK" };
  function engine(c) {
    if (c.gfx === "vulkan") return drivers[c.driver];
    if (c.gfx === "dxmt") return "DXMT";
    if (c.gfx === "gptk") return "GPTK";
  }
  function matchedGroups(configs) {
    const groups = new Map();
    for (const c of configs) {
      if (!Number.isFinite(c.fps_avg_median) || !engine(c)) continue;
      const key = JSON.stringify([c.chip, c.ram_gb, c.env]);
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(c);
    }
    const matches = [];
    for (const rows of groups.values()) {
      // DXMT/GPTK may occur with either VM driver. Two VM variants alone are not two engines.
      rows.sort((a, b) => b.installs - a.installs || b.sessions - a.sessions);
      const other = rows.find((c) => engine(c) !== engine(rows[0]));
      if (!other) continue;
      matches.push({ rows, coverage: other.installs, sessions: rows[0].sessions + other.sessions });
    }
    return matches.sort((a, b) => b.coverage - a.coverage || b.sessions - a.sessions);
  }
  function element(tag, value) {
    const node = document.createElement(tag);
    if (value !== undefined) node.textContent = value;
    return node;
  }
  function results(rows) {
    const table = element("table");
    table.className = "engine-table";
    const head = table.createTHead().insertRow();
    for (const key of ["engine", "fps", "low", "sessions", "installs"]) {
      const th = element("th", text(key)); th.scope = "col"; head.append(th);
    }
    const body = table.createTBody();
    const peak = Math.max(...rows.map((c) => c.fps_avg_median));
    for (const c of rows) {
      const row = body.insertRow(), name = element("th", engine(c));
      name.scope = "row";
      name.append(element("small", c.gfx === "vulkan" ? "Vulkan" : `${text("vm")}: ${drivers[c.driver]}`));
      row.append(name);
      const fps = row.insertCell(), bar = element("span"), fill = element("span");
      bar.className = "fps-bar"; bar.setAttribute("aria-hidden", "true");
      fill.style.width = `${peak ? c.fps_avg_median / peak * 100 : 0}%`;
      bar.append(fill); fps.append(number(c.fps_avg_median, 1), bar);
      row.insertCell().textContent = number(c.fps_low1_median, 1);
      row.insertCell().textContent = number(c.sessions);
      row.insertCell().textContent = number(c.installs);
      for (let i = 1; i < row.cells.length; i++) row.cells[i].dataset.label = head.cells[i].textContent;
    }
    return table;
  }
  window.steamacEngineComparison = function (box, configs) {
    const groups = matchedGroups(configs);
    if (!groups.length) { box.replaceChildren(element("p", text("missing"))); return; }
    const select = element("select"), output = element("div"), note = element("p", text("note"));
    select.setAttribute("aria-label", text("mac"));
    for (const { rows: [c] } of groups) {
      select.add(new Option(`${c.chip} · ${number(c.ram_gb)} GB${c.env ? ` · ${c.env}` : ""}`));
    }
    select.hidden = groups.length === 1;
    const config = select.hidden ? element("strong", select.value) : select;
    output.className = "engine-results"; output.setAttribute("aria-live", "polite");
    note.className = "note";
    const show = () => output.replaceChildren(results(groups[select.selectedIndex].rows));
    select.addEventListener("change", show); show();
    box.replaceChildren(config, output, note);
  };
})();
