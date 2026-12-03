// =====================================================
// C1 Found Item - RETRIEVE: details of one found item (FR3.3)
//   Everyone logged in sees the public details.
//   Admin also sees the hidden detail and storage place.
// =====================================================
let me = null;
const itemId = getQueryParam("id");

async function loadItem() {
    if (!itemId) {
        showMessage("message", "error", "No item selected.");
        return;
    }

    const { data: item, error } = await sb.from("found_item")
        .select("*, category(name), location(name)")
        .eq("id", itemId).maybeSingle();

    if (error) { showMessage("message", "error", friendlyError(error)); return; }
    if (!item) { showMessage("message", "error", "Found item not found."); return; }

    document.getElementById("item-name").textContent = displayId("FI", item.id) + " · " + item.item_name;
    document.getElementById("item-status").innerHTML = statusBadge(item.status);
    document.getElementById("item-category").textContent = item.category ? item.category.name : "-";
    document.getElementById("item-location").textContent = item.location ? item.location.name : "-";
    document.getElementById("item-date").textContent = formatDate(item.date_found);
    document.getElementById("item-description").textContent = item.description;

    if (item.photo_url) {
        const photo = document.getElementById("item-photo");
        photo.src = item.photo_url;
        photo.classList.remove("d-none");
    } else {
        document.getElementById("item-nophoto").classList.remove("d-none");
    }

    // What the user can do with this item
    const action = document.getElementById("item-action");
    if (me.role === "Admin") {
        action.innerHTML = "<a class='btn btn-outline-primary w-100' href='items.html?q=" +
            encodeURIComponent(item.item_name) + "'>Manage in Found Items</a>";
        await loadSecret(item.id);
    } else if (item.created_by === me.id) {
        action.innerHTML = "<div class='alert alert-info small mb-0'>You turned in this item, so you cannot claim it.</div>";
    } else if (item.status === "Available" || item.status === "Claimed") {
        action.innerHTML = "<a class='btn btn-primary w-100' href='../claim/claim-form.html?item=" + item.id +
            "'>Verify &amp; Claim</a>";
    } else {
        action.innerHTML = "<div class='alert alert-secondary small mb-0'>This item has already been returned to its owner.</div>";
    }

    document.getElementById("item-section").classList.remove("d-none");
}

// Admin only (the database refuses this for students)
async function loadSecret(id) {
    const { data } = await sb.from("found_item_secret")
        .select("hidden_detail, storage_place").eq("found_item_id", id).maybeSingle();
    document.getElementById("secret-detail").textContent = data ? data.hidden_detail : "-";
    document.getElementById("secret-storage").textContent = data ? data.storage_place : "-";
    document.getElementById("secret-card").classList.remove("d-none");
}

(async () => {
    me = await initLayout("any");
    if (!me) return;
    await loadItem();
})();
