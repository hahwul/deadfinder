const menuDialog = document.querySelector("#navigation");
document
  .querySelector(".menu")
  .addEventListener("click", () => menuDialog.showModal());
document.addEventListener("click", (event) => {
  if (event.target instanceof HTMLDialogElement) {
    const rect = event.target.getBoundingClientRect();
    if (
      event.clientX < rect.left ||
      event.clientX > rect.right ||
      event.clientY < rect.top ||
      event.clientY > rect.bottom
    )
      event.target.close();
  }
});

const examples = document.querySelectorAll(".examples button");
for (const button of examples) {
  button.addEventListener("click", () => {
    for (const item of examples) {
      item.setAttribute("aria-pressed", item === button);
      document.getElementById(item.getAttribute("aria-controls")).hidden =
        item !== button;
    }
  });
}

// Copy only the code, excluding prompts, captions and the final newline.
const feedback = document.querySelector(".feedback");
let feedbackTimeout;
for (const block of document.querySelectorAll(
  ".command, .code-block:not(.sample)",
)) {
  const code = block.querySelector("code");
  const button = document
    .querySelector("#copy-button")
    .content.firstElementChild.cloneNode(true);
  block.append(button);
  button.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(code.textContent.replace(/\n$/, ""));
      feedback.textContent = "Copied to clipboard";
    } catch {
      window.getSelection().selectAllChildren(code);
      feedback.textContent = "Code selected. Copy it manually.";
    }
    clearTimeout(feedbackTimeout);
    feedbackTimeout = setTimeout(() => {
      feedback.textContent = "";
    }, 2000);
  });
}

const links = [...document.querySelectorAll(".toc a")];
if (links.length) {
  const headings = links.map((link) =>
    document.getElementById(decodeURIComponent(link.hash.slice(1))),
  );
  function updateLocation() {
    const threshold = document.querySelector(".topbar").offsetHeight + 32;
    let active = 0;
    headings.forEach((heading, i) => {
      if (heading && heading.getBoundingClientRect().top <= threshold)
        active = i;
    });
    if (
      window.scrollY + window.innerHeight >=
      document.documentElement.scrollHeight - 1
    ) {
      active = links.length - 1;
    }
    links.forEach((link, i) => {
      if (i === active) link.setAttribute("aria-current", "location");
      else link.removeAttribute("aria-current");
    });
  }
  updateLocation();
  window.addEventListener("scroll", updateLocation, { passive: true });
  window.addEventListener("resize", updateLocation);
}

// On small screens each value is paired with its column heading.
for (const table of document.querySelectorAll(".table-scroll table")) {
  const labels = [...table.querySelectorAll("thead th")].map(
    (th) => th.textContent,
  );
  for (const row of table.querySelectorAll("tbody tr")) {
    for (const cell of row.cells) cell.dataset.label = labels[cell.cellIndex];
  }
  table.classList.add("responsive");
}
