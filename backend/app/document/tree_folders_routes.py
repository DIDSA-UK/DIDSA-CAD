"""User folders' HTTP routes (`docs/assembly-tree/spec.md` section 15; tree overhaul scope 14.2, #18): POST
`/parts/{id}/tree-folders`, PATCH / DELETE `/parts/{id}/tree-folders/{folder_id}`.

A folder groups some of one Part's own occurrences in that Part's level of the assembly tree. Display only: nothing here touches
geometry, mates, solving or export. The folders come back to a client with the tree answer (`assembly_tree.py`, `folders`), so
there is no listing call. Split out of `router.py` like `scenes_routes.py`; `router.py` includes `tree_folders_router`."""

from __future__ import annotations

import uuid

from fastapi import APIRouter, HTTPException, Response

from app.document.models import Part, TreeFolder
from app.document.schemas import TreeFolderCreate, TreeFolderResponse, TreeFolderUpdate
from app.document.store import get_part_or_404

tree_folders_router = APIRouter()

MAX_NAME_LENGTH = 80


def ordered_members(part: Part, folder: TreeFolder) -> list[str]:
    """`folder`'s members in the Part's occurrence order, leaving out ids that are no longer among its occurrences."""
    members = set(folder.occurrence_ids)
    return [o.id for o in part.occurrences if o.id in members]


def _response(part: Part, folder: TreeFolder) -> TreeFolderResponse:
    return TreeFolderResponse(id=folder.id, name=folder.name, occurrence_ids=ordered_members(part, folder))


def _name_or_422(name: str) -> str:
    stripped = name.strip()
    if not stripped:
        raise HTTPException(status_code=422, detail={"type": "blank_name", "message": "name must not be blank"})
    if len(stripped) > MAX_NAME_LENGTH:
        raise HTTPException(status_code=422, detail={"type": "name_too_long", "message": f"name is at most {MAX_NAME_LENGTH} characters"})
    return stripped


def _members_or_422(part: Part, occurrence_ids: list[str]) -> list[str]:
    """Every id must be one of the Part's own occurrences (a pattern copy, a nested path or a foreign id is not); a repeated id is
    taken once. Stored in the Part's occurrence order."""
    placed = {o.id for o in part.occurrences}
    unknown = [oid for oid in occurrence_ids if oid not in placed]
    if unknown:
        raise HTTPException(
            status_code=422,
            detail={"type": "occurrence_not_found", "message": "not an occurrence of this Part", "occurrence_ids": unknown},
        )
    wanted = set(occurrence_ids)
    return [o.id for o in part.occurrences if o.id in wanted]


def _take_from_other_folders(part: Part, keep: TreeFolder, members: list[str]) -> None:
    """Adding a member takes it out of any other folder of the Part (an occurrence is in at most one)."""
    moving = set(members)
    for folder in part.tree_folders:
        if folder is not keep and moving.intersection(folder.occurrence_ids):
            folder.occurrence_ids = [oid for oid in folder.occurrence_ids if oid not in moving]


def _folder_or_404(part: Part, folder_id: str) -> TreeFolder:
    for folder in part.tree_folders:
        if folder.id == folder_id:
            return folder
    raise HTTPException(status_code=404, detail="Folder not found")


@tree_folders_router.post("/parts/{part_id}/tree-folders", response_model=TreeFolderResponse, status_code=201)
def create_tree_folder(part_id: str, payload: TreeFolderCreate) -> TreeFolderResponse:
    """A new folder, last in the folder order, holding `occurrence_ids` (taken out of any other folder of the Part)."""
    part = get_part_or_404(part_id)
    if not part.occurrences:
        # D1-6: a Part with no occurrences is not an assembly level: the tree answers no folders for it, so one made here never shows.
        raise HTTPException(status_code=422, detail={"type": "not_assembly", "message": "this Part places no components"})
    name = _name_or_422(payload.name)
    members = _members_or_422(part, payload.occurrence_ids)
    folder = TreeFolder(id=str(uuid.uuid4()), name=name, occurrence_ids=members)
    _take_from_other_folders(part, folder, members)
    part.tree_folders.append(folder)
    return _response(part, folder)


@tree_folders_router.patch("/parts/{part_id}/tree-folders/{folder_id}", response_model=TreeFolderResponse)
def update_tree_folder(part_id: str, folder_id: str, payload: TreeFolderUpdate) -> TreeFolderResponse:
    """Rename and / or set the whole member list. Checked before anything changes: a 422 leaves every folder as it was."""
    part = get_part_or_404(part_id)
    folder = _folder_or_404(part, folder_id)
    name = _name_or_422(payload.name) if payload.name is not None else folder.name
    members = _members_or_422(part, payload.occurrence_ids) if payload.occurrence_ids is not None else None
    folder.name = name
    if members is not None:
        _take_from_other_folders(part, folder, members)
        folder.occurrence_ids = members
    return _response(part, folder)


@tree_folders_router.delete("/parts/{part_id}/tree-folders/{folder_id}", status_code=204)
def delete_tree_folder(part_id: str, folder_id: str) -> Response:
    """The folder goes; its members stay where they are in the Part (back to the level)."""
    part = get_part_or_404(part_id)
    part.tree_folders.remove(_folder_or_404(part, folder_id))
    return Response(status_code=204)
