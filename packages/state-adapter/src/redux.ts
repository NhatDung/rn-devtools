import type { StoreAdapter } from './index';

interface ReduxStore {
  getState(): unknown;
  dispatch(action: any): unknown;
  subscribe(listener: () => void): () => void;
}

const REPLACE = '@@rndt/REPLACE_STATE';

/**
 * Redux adapter. Dispatch works with any store. State injection (setPath/replaceState) requires
 * wrapping the root reducer with `withRndtReplace` so a REPLACE action can swap the state.
 */
export function reduxAdapter(id: string, store: ReduxStore): StoreAdapter {
  let lastAction: unknown;
  const orig = store.dispatch.bind(store);
  store.dispatch = (action: any) => {
    lastAction = action;
    return orig(action);
  };
  return {
    id,
    library: 'redux',
    getState: () => store.getState(),
    replaceState: (state) => orig({ type: REPLACE, payload: state }),
    dispatch: (action) => store.dispatch(action),
    subscribe: (cb) =>
      store.subscribe(() => {
        cb(store.getState(), lastAction);
        lastAction = undefined;
      }),
  };
}

export function withRndtReplace<S, A extends { type: string; payload?: any }>(
  reducer: (state: S | undefined, action: A) => S,
) {
  return (state: S | undefined, action: A): S =>
    action.type === REPLACE ? (action.payload as S) : reducer(state, action);
}
