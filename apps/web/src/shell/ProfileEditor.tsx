import { useState, type FormEvent } from "react";
import { isDotLink, makeThumbnail, type AccountProfile } from "./profile.ts";

type Props = {
  profile: AccountProfile;
  saving: boolean;
  onSave(changes: Partial<AccountProfile>): Promise<void>;
};

export function ProfileEditor({ profile, saving, onSave }: Props) {
  const [name, setName] = useState(profile.display_name);
  const [picture, setPicture] = useState(profile.picture);
  const [dot, setDot] = useState(profile.dot_url ?? "");
  const [reading, setReading] = useState(false);
  const [message, setMessage] = useState("");
  const [error, setError] = useState("");

  const dirty = name.trim() !== profile.display_name || picture !== profile.picture || dot.trim() !== (profile.dot_url ?? "");

  function resetDraft() {
    setName(profile.display_name);
    setPicture(profile.picture);
    setDot(profile.dot_url ?? "");
    setMessage("");
    setError("");
  }

  async function choosePicture(file?: File) {
    if (!file) return;
    setReading(true); setError(""); setMessage("");
    try { setPicture(await makeThumbnail(file)); }
    catch (cause) { setError(cause instanceof Error ? cause.message : "Unable to read this picture."); }
    finally { setReading(false); }
  }

  async function save(event: FormEvent) {
    event.preventDefault();
    if (!dirty || reading || saving) return;
    setError("");
    const changes: Partial<AccountProfile> = {};
    const url = dot.trim();
    if (url && !isDotLink(url)) {
      setError("Paste your full https://chatgpt.com/dots?id=… link or leave the field blank.");
      return;
    }
    if (url !== (profile.dot_url ?? "")) changes.dot_url = url || null;
    if (name.trim() !== profile.display_name) changes.display_name = name.trim();
    if (picture !== profile.picture) changes.picture = picture;
    try {
      await onSave(changes);
      setName(name.trim()); setDot(url); setMessage("Profile saved.");
    } catch { setError("Unable to save your profile. Please try again."); }
  }

  return <form className="account-form profile-form" onSubmit={save}>
    <fieldset disabled={reading || saving}>
      <legend className="visually-hidden">Profile details</legend>
      <label>Account name<input autoComplete="nickname" maxLength={80} value={name}
        onChange={event => { setName(event.target.value); setMessage(""); }} /></label>
      {picture && <img className="profile-preview" alt="Profile picture preview" src={picture} />}
      <label>Profile picture<input type="file" accept="image/jpeg,image/png,image/webp" onChange={event => {
        void choosePicture(event.target.files?.[0]); event.target.value = "";
      }} /></label>
      {picture && <button className="profile-edit" type="button" onClick={() => { setPicture(null); setMessage(""); setError(""); }}>Remove picture</button>}
      <label>Private Dot link<input type="url" autoComplete="off" autoCapitalize="none" spellCheck={false}
        placeholder="https://chatgpt.com/dots?id=…" maxLength={512} value={dot}
        onChange={event => { setDot(event.target.value); setMessage(""); setError(""); }} /></label>
      <p className="account-note">The Dot button in Muffly opens this ChatGPT link. Clear the field to remove the shortcut.</p>
      <div className="profile-form-actions">
        <button type="submit" disabled={!dirty} className="account-action">{saving ? "Saving…" : "Save profile"}</button>
        {dirty && <button type="button" className="profile-edit" onClick={resetDraft}>Cancel</button>}
      </div>
    </fieldset>
    {message && <p role="status">{message}</p>}
    {reading && <p role="status">Preparing picture…</p>}
    {error && <p className="account-error" role="alert">{error}</p>}
  </form>;
}
