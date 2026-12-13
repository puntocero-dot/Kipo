// Carga asíncrona simple con estado de carga/error y recarga manual.
import { useCallback, useEffect, useRef, useState } from 'react';
import { lendingErrorMessage } from '../api/errors';

export function useLoad<T>(loader: () => Promise<T>, deps: unknown[]) {
  const [data, setData] = useState<T | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const seq = useRef(0);
  const loaderRef = useRef(loader);
  loaderRef.current = loader;

  const reload = useCallback(async () => {
    const mine = ++seq.current;
    setLoading(true);
    setError(null);
    try {
      const res = await loaderRef.current();
      if (mine === seq.current) setData(res);
    } catch (e) {
      if (mine === seq.current) {
        setData(null);
        setError(lendingErrorMessage(e));
      }
    } finally {
      if (mine === seq.current) setLoading(false);
    }
  }, []);

  useEffect(() => {
    reload();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, deps);

  return { data, loading, error, reload };
}
