/**
 * Category Operations
 */

import * as LRR from "lrr-common";
import * as Server from "lrr-server";
import I18N from "i18n";

const Category = {};

Category.categories = [];
Category.saveQueue = Promise.resolve();
Category.saveRevision = 0;
Category.listIndex = null;

function ensureListIndex() {
    if (Category.listIndex) return Category.listIndex;
    const indexList = (ulId) => {
        const ul = document.getElementById(ulId);
        if (!ul) return [];
        const items = Array.from(ul.children).filter((el) => el.tagName === "LI" && el.querySelector("input[type='checkbox']"));
        return items.map((li) => {
            const checkbox = li.querySelector("input[type='checkbox']");
            const label = li.querySelector("label");
            const text = (label ? label.textContent : li.textContent || "").trim().toLowerCase();
            return { li, checkbox, id: checkbox ? checkbox.id : "", text };
        });
    };
    Category.listIndex = {
        tanks: indexList("tankoubonlist"),
        archives: indexList("archivelist"),
    };
    return Category.listIndex;
}

Category.filterArchiveList = function () {
    const query = (document.getElementById("category-archive-filter")?.value || "").trim().toLowerCase();
    const { tanks, archives } = ensureListIndex();
    const apply = (entries) => {
        for (const entry of entries) {
            entry.li.style.display = !query || entry.text.includes(query) ? "" : "none";
        }
    };
    apply(tanks);
    apply(archives);
};

export function initializeAll() {

    Server.loadBookmarkCategoryId().then(_ => {
        Category.loadCategories();
    });

    // bind events to DOM
    $(document).on("change.category", "#category", Category.updateCategoryDetails);
    $(document).on("change.catname", "#catname", Category.saveCurrentCategoryDetails);
    $(document).on("change.catsearch", "#catsearch", Category.saveCurrentCategoryDetails);
    $(document).on("change.pinned", "#pinned", Category.saveCurrentCategoryDetails);
    $(document).on("change.bookmark-link", "#bookmark-link", Category.updateBookmarkLink);
    $(document).on("click.new-static", "#new-static", () => Category.addNewCategory(false));
    $(document).on("click.new-dynamic", "#new-dynamic", () => Category.addNewCategory(true));
    $(document).on("click.predicate-help", "#predicate-help", Category.predicateHelp);
    $(document).on("click.delete", "#delete", Category.deleteSelectedCategory);
    $(document).on("input.category-archive-filter", "#category-archive-filter", Category.filterArchiveList);
    $(document).on("click.return", "#return", () => { window.location.href = new LRR.ApiURL("/"); });

};

Category.addNewCategory = function (isDynamic) {
    LRR.showPopUp({
        title: I18N.NewCategory,
        input: "text",
        inputPlaceholder: I18N.CategoryDefaultName,
        inputAttributes: {
            autocapitalize: "off",
        },
        showCancelButton: true,
        reverseButtons: true,
        inputValidator: (value) => {
            if (!value) {
                return I18N.MissingCatName;
            }
            return undefined;
        },
    }).then((result) => {
        if (result.isConfirmed) {
            // Initialize dynamic collections with a bogus search
            const searchtag = isDynamic ? "language:english" : "";

            // Make an API request to create category, search is empty -> static, otherwise dynamic
            const params = new URLSearchParams({ name: result.value, search: searchtag });
            Server.callAPI(`/api/categories?${params}`, "PUT", `Category "${result.value}" created!`, "Error creating category:",
                (data) => {
                    // Reload categories and select the newly created ID
                    Category.loadCategories(data.category_id);
                },
            );
        }
    });
};

Category.loadCategories = function (selectedID) {
    fetch(new LRR.ApiURL("/api/categories"))
        .then((response) => response.json())
        .then((data) => {
            // Save data clientside for reference in later functions
            Category.categories = data;

            // Clear combobox and fill it again with categories from the API
            const catCombobox = document.getElementById("category");
            catCombobox.options.length = 0;
            // Add default
            catCombobox.options[catCombobox.options.length] = new Option("-- " + I18N.NoCategory + " --", "", true, false);

            // Add categories, select if the ID matches the optional argument
            data.forEach((c) => {
                const newOption = new Option(c.name, c.id, false, c.id === selectedID);
                catCombobox.options[catCombobox.options.length] = newOption;
            });
            // Update form with selected category details
            Category.updateCategoryDetails();
        })
        .catch((error) => LRR.showErrorToast(I18N.CategoryFetchError, error));
};

Category.updateCategoryDetails = function () {
    // Get selected category ID and find it in the reference array
    const categoryID = document.getElementById("category").value;
    const category = Category.categories.find((x) => x.id === categoryID);

    $("#staticcontent").hide();
    $("#bookmarklinkfield").hide();
    $("#dynamicplaceholder").show();

    $(".tag-options").hide();
    if (!category) return;
    $(".tag-options").show();

    document.getElementById("catname").value = category.name;
    document.getElementById("catsearch").value = category.search;
    document.getElementById("pinned").checked = Number(category.pinned) === 1;

    if (category.search === "") {
        // Show tankoubons and archives if static and check the matching IDs
        document.getElementById("bookmark-link").checked = (localStorage.getItem("bookmarkCategoryId") === category.id);
        $("#staticcontent").show();
        $("#bookmarklinkfield").show();
        $("#dynamicplaceholder").hide();
        $("#predicatefield").hide();

        // Order checked items first while keeping server-sorted alphabetical order
        // within checked and unchecked groups in a single O(N) DocumentFragment pass.
        const memberSet = new Set(Array.isArray(category.archives) ? category.archives : []);
        const { tanks, archives } = ensureListIndex();
        const reorder = (ulId, entries) => {
            const ul = document.getElementById(ulId);
            if (!ul || entries.length === 0) return;
            const checkedFrag = document.createDocumentFragment();
            const uncheckedFrag = document.createDocumentFragment();
            for (const entry of entries) {
                const isMember = memberSet.has(entry.id);
                if (entry.checkbox) entry.checkbox.checked = isMember;
                (isMember ? checkedFrag : uncheckedFrag).appendChild(entry.li);
            }
            ul.appendChild(checkedFrag);
            ul.appendChild(uncheckedFrag);
        };
        reorder("tankoubonlist", tanks);
        reorder("archivelist", archives);
        Category.filterArchiveList();
    } else {
        // Show predicate field if dynamic
        $("#predicatefield").show();
        $("#bookmarklinkfield").hide();
    }
};

Category.saveCurrentCategoryDetails = function () {
    // Get selected category ID
    const categoryID = document.getElementById("category").value;
    const catName = document.getElementById("catname").value;
    const searchtag = document.getElementById("catsearch").value;
    const pinned = document.getElementById("pinned").checked ? "1" : "0";
    Category.saveRevision += 1;
    const revision = Category.saveRevision;
    const params = new URLSearchParams({ name: catName, search: searchtag, pinned });

    Category.indicateSaving();

    // Serialize full-state updates so a slower older request cannot overwrite a newer edit.
    Category.saveQueue = Category.saveQueue
        .catch(() => undefined)
        .then(() => Server.callAPI(`/api/categories/${categoryID}?${params}`, "PUT", null, "Error updating category:",
            (data) => {
                if (revision !== Category.saveRevision) return;
                Category.indicateSaved();
                const selectedID = document.getElementById("category").value;
                Category.loadCategories(selectedID || data.category_id);
            },
        ));
};

Category.updateBookmarkLink = function () {
    const categoryID = document.getElementById("category").value;
    const isChecked = document.getElementById("bookmark-link").checked;
    const wasChecked = (localStorage.getItem("bookmarkCategoryId") === categoryID);

    if (!categoryID) {
        return;
    }

    Category.indicateSaving();

    if (isChecked && !wasChecked) {
        Server.callAPI(
            `/api/categories/bookmark_link/${categoryID}`,
            "PUT",
            null,
            I18N.BookmarkLinkError,
            () => {
                localStorage.setItem("bookmarkCategoryId", categoryID);
                Category.indicateSaved();
            }
        );
    } else if (!isChecked && wasChecked) {
        Server.callAPI(
            "/api/categories/bookmark_link",
            "DELETE",
            null,
            I18N.BookmarkUnlinkError,
            () => {
                localStorage.removeItem("bookmarkCategoryId");
                Category.indicateSaved();
            }
        );
    } else {
        Category.indicateSaved();
    }
};

export function updateArchiveInCategory(id, checked) {
    const categoryID = document.getElementById("category").value;
    const checkbox = document.getElementById(id);
    Category.indicateSaving();
    // PUT/DELETE api/categories/catID/archiveID
    Server.callAPI(`/api/categories/${categoryID}/${id}`, checked ? "PUT" : "DELETE", null, I18N.CategoryEditError,
        () => {
            // Update local membership in-place without re-sorting thousands of DOM rows
            // or resetting the user's scroll position.
            const category = Category.categories.find((x) => x.id === categoryID);
            if (category) {
                const list = Array.isArray(category.archives) ? category.archives : [];
                if (checked) {
                    if (!list.includes(id)) list.push(id);
                } else {
                    category.archives = list.filter((item) => item !== id);
                }
            }
            Category.indicateSaved();
        },
        () => {
            if (checkbox) checkbox.checked = !checked;
        },
    );
};

Category.deleteSelectedCategory = function () {
    const categoryID = document.getElementById("category").value;
    LRR.showPopUp({
        text: I18N.CategoryDeleteConfirm,
        icon: "warning",
        showCancelButton: true,
        focusConfirm: false,
        confirmButtonText: I18N.ConfirmYes,
        reverseButtons: true,
        confirmButtonColor: "#d33",
    }).then((result) => {
        if (result.isConfirmed) {
            Server.callAPI(`/api/categories/${categoryID}`, "DELETE", I18N.CategoryDeleted, I18N.CategoryDeleteError,
                () => {
                    // Reload categories to show the archive list properly
                    Category.loadCategories();
                },
            );
        }
    });
};

Category.indicateSaving = function () {
    document.getElementById("status").innerHTML = `<i class="fas fa-spin fa-2x fa-compact-disc"></i> Saving your modifications...`;
};

Category.indicateSaved = function () {
    document.getElementById("status").innerHTML = `<i class="fas fa-2x fa-check-circle"></i> Saved!`;
};

Category.predicateHelp = function () {
    LRR.toast({
        toastId: "predicateHelp",
        heading: I18N.CategoryPredicateTitle,
        text: I18N.CategoryPredicateHelp,
        icon: "info",
        hideAfter: 20000,
    });
};
