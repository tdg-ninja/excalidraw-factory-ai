import React from "react";

import { KEYS } from "@excalidraw/common";

import { Excalidraw } from "../index";

import { API } from "./helpers/api";
import { Keyboard, UI, Pointer } from "./helpers/ui";
import { getTextEditor } from "./queries/dom";
import {
  fireEvent,
  mockBoundingClientRect,
  render,
  restoreOriginalGetBoundingClientRect,
  waitFor,
} from "./test-utils";

const mouse = new Pointer("mouse");

vi.mock("../data/filesystem.ts", async (importOriginal) => {
  const module = await importOriginal();
  return {
    __esmodule: true,
    // @ts-ignore
    ...module,
    fileSave: vi.fn(() => Promise.resolve({ name: "test.excalidraw" })),
  };
});

describe("shortcuts", () => {
  it("Clear canvas shortcut should display confirm dialog", async () => {
    await render(
      <Excalidraw
        initialData={{ elements: [API.createElement({ type: "rectangle" })] }}
        handleKeyboardGlobally
      />,
    );

    expect(window.h.elements.length).toBe(1);

    Keyboard.withModifierKeys({ ctrl: true }, () => {
      Keyboard.keyDown(KEYS.DELETE);
    });
    const confirmDialog = document.querySelector(".confirm-dialog")!;
    expect(confirmDialog).not.toBe(null);

    fireEvent.click(confirmDialog.querySelector('[aria-label="Confirm"]')!);

    await waitFor(() => {
      expect(window.h.elements[0].isDeleted).toBe(true);
    });
  });

  // regression test for #9281: CTRL/CMD+S while editing text must not let the
  // browser's native "save page as HTML" dialog fire
  describe("Ctrl/Cmd+S while editing text", () => {
    beforeAll(() => {
      mockBoundingClientRect({ width: 800, height: 400 });
    });

    afterAll(() => {
      restoreOriginalGetBoundingClientRect();
    });

    it("prevents the browser default so the scene is saved instead", async () => {
      await render(<Excalidraw handleKeyboardGlobally />);

      const textElement = UI.createElement("text");
      mouse.clickOn(textElement);
      const editor = await getTextEditor();

      const dispatched = fireEvent.keyDown(editor, {
        key: KEYS.S,
        ctrlKey: true,
      });

      // fireEvent returns false when a handler called preventDefault(),
      // meaning Excalidraw intercepted the save shortcut
      expect(dispatched).toBe(false);

      // and the scene is actually saved to the active file
      await waitFor(() => {
        expect(window.h.state.fileHandle).toEqual({ name: "test.excalidraw" });
      });
    });

    it("still bails on unrelated keys while editing text", async () => {
      await render(<Excalidraw handleKeyboardGlobally />);

      const textElement = UI.createElement("text");
      mouse.clickOn(textElement);
      const editor = await getTextEditor();

      const dispatched = fireEvent.keyDown(editor, { key: "a" });

      expect(dispatched).toBe(true);
    });
  });
});
