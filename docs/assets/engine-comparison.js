// The public API already computes medians per configuration. Keep each row intact:
// combining medians (even weighted by sessions) would not recover the median FPS.
(function () {
  "use strict";
  const { translator, number } = window.steamacList;
  const { text, tr } = translator({
    games: ["Popular games", "Juegos populares", "Популярные игры", "热门游戏"],
    back: ["Scroll left", "Desplazar a la izquierda", "Прокрутить влево", "向左滚动"],
    forward: ["Scroll right", "Desplazar a la derecha", "Прокрутить вправо", "向右滚动"],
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
  function picker(key, items, selected, onChange) {
    const group = element("div"), head = element("div"), heading = element("span"), current = element("b");
    const rail = element("div");
    group.className = `engine-picker engine-${key}`;
    head.className = "engine-picker-head";
    heading.id = `engine-${key}-label`;
    heading.append(tr(key));
    head.append(heading, current);
    rail.className = "engine-rail";
    rail.setAttribute("role", "radiogroup");
    rail.setAttribute("aria-labelledby", heading.id);
    group.append(head, rail);

    const cards = items.map(({ title, icon, caption }, i) => {
      const card = element("label"), radio = element("input");
      card.className = "engine-card"; card.title = title;
      radio.type = "radio"; radio.name = `engine-${key}`; radio.value = i;
      radio.setAttribute("aria-label", title);
      radio.checked = i === selected;
      radio.addEventListener("change", () => {
        current.textContent = title;
        card.scrollIntoView({ block: "nearest", inline: "nearest" });
        onChange(i);
      });
      card.append(radio, icon, element("span", caption));
      rail.append(card);
      return card;
    });
    current.textContent = items[selected].title;
    if (items.length > 1) {
      function arrow(direction, label) {
        const button = element("button", direction < 0 ? "‹" : "›");
        button.type = "button";
        const hint = element("span"); hint.className = "visually-hidden"; hint.append(tr(label));
        button.append(hint);
        button.addEventListener("click", () => rail.scrollBy({ left: direction * (rail.clientWidth - 32) }));
        head.append(button);
        return button;
      }
      const back = arrow(-1, "back"), forward = arrow(1, "forward");
      function updateArrows() {
        const end = rail.scrollWidth - rail.clientWidth;
        back.hidden = forward.hidden = end <= 1;
        back.disabled = rail.scrollLeft <= 1;
        forward.disabled = rail.scrollLeft >= end - 1;
      }
      rail.addEventListener("scroll", updateArrows, { passive: true });
      new ResizeObserver(updateArrows).observe(rail);
      // A language change rebuilds the labels; keep the chosen Mac in view.
      if (selected) requestAnimationFrame(() => { rail.scrollLeft = cards[selected].offsetLeft; });
    }
    return group;
  }
  function gamePicker(box, games, choose) {
    const items = games.map((game) => {
      const title = window.steamacList.gameName(game), icon = window.steamacList.art(game);
      // Steam doesn't publish a standard capsule URL for every title.
      icon.style.setProperty("--cover-hue", game.appid % 360);
      return { title, icon, caption: title };
    });
    box.replaceChildren(picker("games", items, 0, (i) => choose(games[i].appid)));
  }
  function macItem({ rows: [c] }) {
    const model = c.chip.replace(/^Apple /, "");
    const [chip, ...tier] = model.split(" ");
    const icon = element("span"), badge = element("b", chip);
    icon.className = "engine-chip";
    if (tier.length) badge.append(element("small", tier.join(" ")));
    icon.append(badge);
    const ram = `${number(c.ram_gb)} GB`;
    const caption = c.env ? `${ram} · ${c.env}` : ram;
    return { title: `${model} · ${caption}`, icon, caption };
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
  function render(box, configs) {
    const groups = matchedGroups(configs);
    if (!groups.length) { box.replaceChildren(element("p", text("missing"))); return; }
    const output = element("div"), note = element("p", text("note"));
    output.className = "engine-results"; output.setAttribute("aria-live", "polite");
    note.className = "note";
    const show = (i) => output.replaceChildren(results(groups[i].rows));
    const selected = Number(box.querySelector("input:checked")?.value) || 0;
    const index = selected < groups.length ? selected : 0;
    box.replaceChildren(picker("mac", groups.map(macItem), index, show), output, note);
    show(index);
  }
  window.steamacEngineComparison = Object.freeze({ gamePicker, render });
})();
