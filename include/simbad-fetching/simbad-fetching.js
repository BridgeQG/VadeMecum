(() => {
  // Builds an object preview from the catalog record and names used on the page.
  function sourcePreview(object) {
    const card = document.createElement("div");
    card.className = "simbad-source-card";
    if (object.thumbnail) {
      const header = document.createElement("figure");
      const image = document.createElement("img");
      image.width = 480;
      image.height = 240;
      image.alt = `Optical sky field centered on ${object.main_id}`;
      image.src = object.thumbnail;
      const credit = document.createElement("figcaption");
      credit.textContent = "DSS2 · STScI/NASA · CDS HiPS2FITS";
      header.append(image, credit);
      card.append(header);
    }

    const content = document.createElement("div");
    content.className = "simbad-source-details";
    const names = document.createElement("div");
    const link = document.createElement("a");
    link.href = object.url;
    link.textContent = object.main_id;
    names.className = "simbad-source-names";
    names.append("Names: ", link);
    for (const name of object.names) {
      if (name === object.main_id) continue;
      names.append(", ", name);
      names.tabIndex = 0;
    }
    content.appendChild(names);

    const degrees = value => Number.isFinite(value) ? `${Number(value.toFixed(4))}°` : null;
    const fields = [
      ["Object type", object.object_type || object.otype],
      ["RA (ICRS)", degrees(object.ra_deg)],
      ["Dec (ICRS)", degrees(object.dec_deg)],
      ["Redshift", object.redshift],
      ["Distance", Number.isFinite(object.distance) ? `${object.distance} ${object.distance_unit}` : null]
    ];
    for (const [label, value] of fields) {
      if (value === null || value === undefined || value === "") continue;
      const line = document.createElement("div");
      line.textContent = `${label}: ${value}`;
      content.appendChild(line);
    }
    card.append(content);
    return card;
  }

  // Shares one preview handler across prose and dynamically mounted cells.
  function initSourcePreviews() {
    if (!window.tippy?.delegate) return;
    const objects = JSON.parse(document.getElementById("simbad-objects").textContent);
    const target = "a[data-simbad-oid]";
    let active;
    const observer = new MutationObserver(() => {
      if (active && !active.reference.isConnected) active.hide();
    });

    window.tippy.delegate(document.body, {
      target,
      trigger: "mouseenter focus click",
      interactive: true,
      appendTo: () => document.body,
      theme: "quarto",
      arrow: false,
      placement: "bottom-start",
      maxWidth: "min(320px, calc(100vw - 24px))",
      role: "dialog",
      onCreate(instance) {
        if (!instance.reference.matches(target)) return;
        instance.setContent(sourcePreview(objects[instance.reference.dataset.simbadOid]));
        instance.reference.setAttribute("aria-haspopup", "dialog");
        instance.popper.querySelector("[role=dialog]").setAttribute("aria-label", "SIMBAD source details");
        const dismiss = event => {
          if (event.key !== "Escape" || !instance.state.isVisible) return;
          event.stopPropagation();
          instance.reference.focus();
          instance.hide();
        };
        instance.reference.addEventListener("keydown", dismiss);
        instance.popper.addEventListener("keydown", dismiss);
      },
      onShow(instance) {
        if (active && active !== instance) active.hide();
        active = instance;
        observer.observe(document.body, {childList: true, subtree: true});
      },
      onHide(instance) {
        if (active === instance) {
          active = null;
          observer.disconnect();
        }
      }
    });

    document.body.addEventListener("click", event => {
      const link = event.target.closest(target);
      if (!link || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      if (event.detail === 0) {
        requestAnimationFrame(() => {
          const preview = link._tippy;
          if (preview?.state.isVisible) preview.popper.querySelector("a").focus();
        });
      }
    });
  }

  if (document.readyState === "loading") {
    window.addEventListener("DOMContentLoaded", initSourcePreviews, {once: true});
  } else {
    initSourcePreviews();
  }
})();
